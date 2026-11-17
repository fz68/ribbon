import Foundation
import Testing
@testable import RibbonCore

private func view(_ paneID: String,
                  _ status: HerdrAgentStatus,
                  session: String? = nil,
                  cwd: String? = nil,
                  workspace: String = "w1",
                  machine: HerdrMachine? = nil) -> HerdrAgentView {
    HerdrAgentView(name: paneID, paneID: paneID, workspaceID: workspace, status: status,
                   cwd: cwd, opencodeSessionID: session, machine: machine)
}

private func snapshot(_ agents: [HerdrAgentView]) -> HerdrSnapshot {
    HerdrSnapshot(agents: agents, contactDate: nil)
}

/// One status and the buckets it belongs to. Internal because it is an
/// `@Test(arguments:)` parameter type.
struct HerdrBucketCase: Sendable, CustomTestStringConvertible {
    let status: HerdrAgentStatus
    let isBlocked: Bool
    let isWorking: Bool
    let isDone: Bool
    let isJumpTarget: Bool
    var testDescription: String { status.rawValue }
}

@Suite final class HerdrMergeTests {
    @Test(arguments: [
        HerdrBucketCase(status: .idle, isBlocked: false, isWorking: false, isDone: false, isJumpTarget: true),
        HerdrBucketCase(status: .working, isBlocked: false, isWorking: true, isDone: false, isJumpTarget: true),
        HerdrBucketCase(status: .blocked, isBlocked: true, isWorking: false, isDone: false, isJumpTarget: true),
        HerdrBucketCase(status: .done, isBlocked: false, isWorking: false, isDone: true, isJumpTarget: true),
        HerdrBucketCase(status: .unknown, isBlocked: false, isWorking: false, isDone: false, isJumpTarget: false),
    ])
    func testStatusBucketMembership(_ testCase: HerdrBucketCase) {
        let delta = HerdrMerge.delta(from: snapshot([view("w1:p1", testCase.status)]),
                                     excludingOpencodeSessionIDs: [])
        #expect(delta.blockedAgents.count == (testCase.isBlocked ? 1 : 0),
                "\(testCase.status.rawValue) blocked membership")
        #expect(delta.workingCount == (testCase.isWorking ? 1 : 0),
                "\(testCase.status.rawValue) working count")
        #expect(delta.hasDone == testCase.isDone, "\(testCase.status.rawValue) done flag")
        #expect(delta.jumpTargets.count == (testCase.isJumpTarget ? 1 : 0),
                "\(testCase.status.rawValue) is a jump target")
        #expect(delta.jumpTargets.first?.status == (testCase.isJumpTarget ? testCase.status : nil),
                "the jump target keeps its status")
    }

    @Test func testAggregatesCountsAndOrdersTheRotation() {
        // Snapshot order is the bridge's pane-id order.
        let current = snapshot([
            view("w1:p1", .idle),
            view("w1:p2", .working),
            view("w1:p4", .blocked),
            view("w1:p5", .working),
            view("w1:p7", .done),
            view("w1:p9", .blocked),
        ])
        let delta = HerdrMerge.delta(from: current, excludingOpencodeSessionIDs: [])

        #expect(delta.workingCount == 2, "both working agents are counted")
        #expect(delta.blockedAgents.map(\.paneID) == ["w1:p4", "w1:p9"],
                "blocked agents keep the pane order")
        #expect(delta.hasDone, "one done agent lights the done state")
        #expect(delta.jumpTargets.map(\.paneID) == ["w1:p4", "w1:p9", "w1:p2", "w1:p5", "w1:p7", "w1:p1"],
                "the rotation is blocked, then working, then done, then idle")
    }

    @Test func testEmptySnapshotYieldsAnEmptyDelta() {
        let delta = HerdrMerge.delta(from: snapshot([]), excludingOpencodeSessionIDs: [])
        #expect(delta.workingCount == 0, "nothing works")
        #expect(delta.blockedAgents.isEmpty, "nothing blocks")
        #expect(!delta.hasDone, "nothing is done")
        #expect(delta.jumpTargets.isEmpty, "there is nothing to jump to")
    }

    @Test func testExcludedOpencodeSessionsAreDropped() {
        // The opencode backend already shows ses_a, so herdr's copy of it must
        // not count, block, or be a jump target.
        let current = snapshot([
            view("w1:p1", .working, session: "ses_a", cwd: "/repo/a"),
            view("w1:p2", .blocked, session: "ses_b"),
            view("w1:p3", .working, session: nil),
        ])
        let delta = HerdrMerge.delta(from: current, excludingOpencodeSessionIDs: ["ses_a"])

        #expect(delta.workingCount == 1, "only the session-less agent still counts as working")
        #expect(delta.blockedAgents.map(\.paneID) == ["w1:p2"],
                "an unrelated session is not excluded")
        #expect(delta.jumpTargets.map(\.paneID) == ["w1:p2", "w1:p3"],
                "the excluded agent is gone from the rotation")
        #expect(delta.hostedOpencodeAgents.map(\.paneID) == ["w1:p1"],
                "only the excluded session is hosted; ses_b is not")
    }

    @Test func testExcludingEveryAgentYieldsAnEmptyDelta() {
        let current = snapshot([
            view("w1:p1", .blocked, session: "ses_a"),
            view("w1:p2", .done, session: "ses_b"),
        ])
        let delta = HerdrMerge.delta(from: current, excludingOpencodeSessionIDs: ["ses_a", "ses_b"])
        #expect(delta.workingCount == 0, "no work is counted")
        #expect(delta.blockedAgents.isEmpty, "no blocked agent is left")
        #expect(!delta.hasDone, "no done agent is left")
        #expect(delta.jumpTargets.isEmpty, "nothing is left to jump to")
        #expect(delta.hostedOpencodeAgents.map(\.paneID) == ["w1:p1", "w1:p2"],
                "every hosted agent is kept for jump routing")
    }

    @Test func testHostedOpencodeAgentsKeepPaneOrderForRouting() {
        // A tap at a session the opencode backend tracks must still be able to
        // focus the herdr pane that hosts it, so the dropped agents are kept.
        let current = snapshot([
            view("w1:p1", .idle, session: "ses_a", workspace: "w2"),
            view("w1:p2", .blocked, session: "ses_b"),
            view("w1:p3", .working, session: "ses_a"),
            view("w1:p4", .working, session: nil),
            view("w1:p5", .done, session: "ses_c"),
        ])
        let delta = HerdrMerge.delta(from: current, excludingOpencodeSessionIDs: ["ses_a"])

        #expect(delta.hostedOpencodeAgents.map(\.paneID) == ["w1:p1", "w1:p3"],
                "hosted agents keep the snapshot's pane-id order")
        #expect(delta.hostedOpencodeAgents.map(\.workspaceID) == ["w2", "w1"],
                "the workspace travels with the hosted agent")
        #expect(delta.hostedOpencodeAgents.allSatisfy { $0.opencodeSessionID == "ses_a" },
                "only the dropped session is hosted")
        #expect(delta.workingCount == 1, "a hosted agent is never counted as working")
        #expect(delta.blockedAgents.map(\.paneID) == ["w1:p2"], "a hosted agent never blocks")
        #expect(delta.jumpTargets.map(\.paneID) == ["w1:p2", "w1:p4", "w1:p5"],
                "hosted agents stay out of the rotation")
    }

    @Test func testArrayOverloadOrdersLocalFirstThenMachinesByID() {
        let mini = HerdrMachine(id: "mini", label: "Mini")
        let studio = HerdrMachine(id: "studio", label: "Studio")
        // Local pane ids sort after the mini one, so only the machine key can
        // put the local agents first.
        let local = snapshot([
            view("w2:p2", .working),
            view("w9:p1", .blocked),
            view("w2:p1", .working),
        ])
        let miniSnapshot = snapshot([
            view("w1:p1", .blocked, machine: mini),
            view("w1:p4", .working, machine: mini),
        ])
        let studioSnapshot = snapshot([
            view("w0:p1", .blocked, machine: studio),
        ])
        let delta = HerdrMerge.delta(from: [miniSnapshot, local, studioSnapshot],
                                     excludingOpencodeSessionIDs: [])

        #expect(delta.blockedAgents.map(\.paneID) == ["w9:p1", "w1:p1", "w0:p1"],
                "local first, then machine id ascending")
        #expect(delta.jumpTargets.filter { $0.status == .working }.map(\.paneID)
                    == ["w2:p1", "w2:p2", "w1:p4"],
                "pane order inside one source survives")
        #expect(delta.workingCount == 3, "counts add up across sources")
    }
}
