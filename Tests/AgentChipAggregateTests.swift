import Foundation
import Testing
@testable import RibbonCore

private func aggregateView(_ paneID: String, _ status: HerdrAgentStatus) -> HerdrAgentView {
    HerdrAgentView(name: paneID, paneID: paneID, workspaceID: "w1", status: status, cwd: nil,
                   opencodeSessionID: nil, machine: nil)
}

/// The herdr side of the merge, built from counts so a case reads as a row.
private func aggregateDelta(blocked: Int = 0,
                            working: Int = 0,
                            done: Bool = false,
                            idle: Int = 0) -> HerdrChipDelta {
    let blockedViews = (1...max(blocked, 1)).prefix(blocked).map {
        aggregateView("b\($0)", .blocked)
    }
    let workingViews = (1...max(working, 1)).prefix(working).map {
        aggregateView("w\($0)", .working)
    }
    let doneViews = done ? [aggregateView("d1", .done)] : []
    let idleViews = (1...max(idle, 1)).prefix(idle).map {
        aggregateView("i\($0)", .idle)
    }
    return HerdrChipDelta(workingCount: workingViews.count,
                          blockedAgents: blockedViews,
                          hasDone: !doneViews.isEmpty,
                          jumpTargets: blockedViews + workingViews + doneViews + idleViews,
                          hostedOpencodeAgents: [])
}

/// One merge input pair and the chip state it must produce.
struct AggregateCase: Sendable, CustomTestStringConvertible {
    let name: String
    let opencode: AgentChipState
    let herdr: HerdrChipDelta?
    let expected: AgentChipState

    var testDescription: String { name }
}

private let aggregateCases = [
    // nil herdr is no contribution: every opencode state passes through.
    AggregateCase(name: "nil herdr keeps off",
                  opencode: .off, herdr: nil, expected: .off),
    AggregateCase(name: "nil herdr keeps idle",
                  opencode: .idle, herdr: nil, expected: .idle),
    AggregateCase(name: "nil herdr keeps busy",
                  opencode: .busy(count: 2), herdr: nil, expected: .busy(count: 2)),
    AggregateCase(name: "nil herdr keeps awaiting",
                  opencode: .awaiting(count: 1), herdr: nil, expected: .awaiting(count: 1)),
    AggregateCase(name: "nil herdr keeps done",
                  opencode: .done, herdr: nil, expected: .done),

    // Empty herdr adds nothing.
    AggregateCase(name: "off plus empty herdr stays off",
                  opencode: .off, herdr: aggregateDelta(), expected: .off),
    AggregateCase(name: "idle plus empty herdr stays idle",
                  opencode: .idle, herdr: aggregateDelta(), expected: .idle),
    AggregateCase(name: "done plus empty herdr stays done",
                  opencode: .done, herdr: aggregateDelta(), expected: .done),

    // An off opencode backend still lights the chip for herdr alone.
    AggregateCase(name: "off plus herdr idle shows idle",
                  opencode: .off, herdr: aggregateDelta(idle: 1), expected: .idle),
    AggregateCase(name: "off plus herdr blocked shows awaiting",
                  opencode: .off, herdr: aggregateDelta(blocked: 1), expected: .awaiting(count: 1)),
    AggregateCase(name: "off plus herdr working shows busy",
                  opencode: .off, herdr: aggregateDelta(working: 2), expected: .busy(count: 2)),
    AggregateCase(name: "off plus herdr done shows done",
                  opencode: .off, herdr: aggregateDelta(done: true), expected: .done),

    // Precedence: awaiting outranks busy and done.
    AggregateCase(name: "idle plus herdr blocked awaits",
                  opencode: .idle, herdr: aggregateDelta(blocked: 2), expected: .awaiting(count: 2)),
    AggregateCase(name: "busy plus herdr blocked awaits",
                  opencode: .busy(count: 1), herdr: aggregateDelta(blocked: 1),
                  expected: .awaiting(count: 1)),
    AggregateCase(name: "done plus herdr blocked awaits",
                  opencode: .done, herdr: aggregateDelta(blocked: 1), expected: .awaiting(count: 1)),
    AggregateCase(name: "awaiting counts add",
                  opencode: .awaiting(count: 2), herdr: aggregateDelta(blocked: 3),
                  expected: .awaiting(count: 5)),

    // Busy outranks done, and busy counts add.
    AggregateCase(name: "busy counts add",
                  opencode: .busy(count: 2), herdr: aggregateDelta(working: 3),
                  expected: .busy(count: 5)),
    AggregateCase(name: "busy outranks herdr done",
                  opencode: .busy(count: 1), herdr: aggregateDelta(done: true),
                  expected: .busy(count: 1)),
    AggregateCase(name: "done plus herdr working is busy",
                  opencode: .done, herdr: aggregateDelta(working: 1), expected: .busy(count: 1)),

    // Done is the last non-idle state.
    AggregateCase(name: "done plus herdr done stays done",
                  opencode: .done, herdr: aggregateDelta(done: true), expected: .done),
    AggregateCase(name: "idle plus herdr done is done",
                  opencode: .idle, herdr: aggregateDelta(done: true), expected: .done),

    // An idle opencode backend is not off: it can carry a herdr contribution.
    AggregateCase(name: "idle plus herdr working is busy",
                  opencode: .idle, herdr: aggregateDelta(working: 1), expected: .busy(count: 1)),
    AggregateCase(name: "idle plus herdr idle stays idle",
                  opencode: .idle, herdr: aggregateDelta(idle: 2), expected: .idle),
]

@Suite final class AgentChipAggregateTests {
    @Test(arguments: aggregateCases)
    func testAggregateMatrix(_ testCase: AggregateCase) {
        let merged = AgentChipAggregate.chip(opencode: testCase.opencode, herdr: testCase.herdr)
        #expect(merged == testCase.expected, "\(testCase.name): merged chip state")
    }

    @Test func testEmptyHerdrDeltaDoesNotResurrectAnOffChip() {
        let merged = AgentChipAggregate.chip(opencode: .off, herdr: aggregateDelta())
        #expect(merged == .off, "no agents on either side keeps the chip collapsed")
    }
}
