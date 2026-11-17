import Foundation
import Testing
import os
@testable import RibbonCore

// MARK: - Fixtures

private let remoteNow = Date(timeIntervalSince1970: 1_700_000_000)

/// One agent object with the fields the decode requires. Built through
/// `JSONSerialization` so the fixture stays data, not escaped source text.
private func agentJSON(paneID: String, status: String, workspace: String = "w1") -> String {
    let object: [String: Any] = [
        "terminal_id": "term_\(paneID)",
        "agent_status": status,
        "workspace_id": workspace,
        "tab_id": "\(workspace):t1",
        "pane_id": paneID,
        "focused": false,
        "revision": 1,
    ]
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

/// One `herdr --machine <id> agent list` answer, id included the way the CLI
/// prints it.
private func envelope(agents: [String]) -> String {
    #"{"id":"cli:agent:list","result":{"type":"agent_list","agents":[\#(agents.joined(separator: ","))]}}"#
}

// MARK: - Scripted runner

/// A process result a test can hand out; `ProcessResult` is not Sendable, so the
/// script stores its fields instead.
private struct FakeResult: Sendable {
    var status: Int32 = 0
    var stdout = Data()
    var timedOut = false
    var launchError: String?

    var processResult: ProcessResult {
        ProcessResult(status: status, stdout: stdout, timedOut: timedOut, launchError: launchError)
    }

    static func ok(_ text: String) -> FakeResult {
        FakeResult(stdout: Data(text.utf8))
    }

    static let failed = FakeResult(status: 2)
}

/// Answers `machine list --json` and every `--machine <id> agent list` from a
/// script instead of spawning herdr.
private final class RemoteRunner: Sendable {
    private struct State: Sendable {
        var calls: [[String]] = []
        var catalog = FakeResult.failed
        var agents: [String: FakeResult] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setCatalog(_ result: FakeResult) {
        state.withLock { $0.catalog = result }
    }

    func setAgentList(machine: String, _ result: FakeResult) {
        state.withLock { $0.agents[machine] = result }
    }

    func run(_ executable: String, _ arguments: [String], _ timeout: TimeInterval,
             _ completion: @escaping (ProcessResult) -> Void) {
        let result = state.withLock { state -> FakeResult in
            state.calls.append(arguments)
            guard arguments.first == "--machine", arguments.count > 1,
                  arguments.last == "list" else {
                return state.catalog
            }
            return state.agents[arguments[1]] ?? .failed
        }
        completion(result.processResult)
    }

    var calls: [[String]] { state.withLock { $0.calls } }

    func agentCalls(_ machine: String) -> [[String]] {
        calls.filter { $0.count > 1 && $0.first == "--machine" && $0[1] == machine }
    }
}

// MARK: - Recorder

private final class RemoteRecorder: Sendable {
    private struct State: Sendable {
        var snapshots: [HerdrSnapshot] = []
        var onMain: [Bool] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func record(_ snapshot: HerdrSnapshot) {
        let onMain = Thread.isMainThread
        state.withLock { state in
            state.snapshots.append(snapshot)
            state.onMain.append(onMain)
        }
    }

    var snapshots: [HerdrSnapshot] { state.withLock { $0.snapshots } }
    var onMain: [Bool] { state.withLock { $0.onMain } }
}

@Suite final class HerdrRemoteBridgeTests {
    init() { _ = TestBootstrap.tempRoot }

    // MARK: - Catalog

    @Test func testCatalogKeepsEnabledMachinesAndFallsBackToTheID() {
        let data = Data(#"[{"id":"mini","label":"Mini","enabled":true},{"id":"studio","label":"Studio","enabled":false},{"id":"nas"}]"#.utf8)
        #expect(HerdrMachine.catalog(from: data) == [HerdrMachine(id: "mini", label: "Mini"),
                                                     HerdrMachine(id: "nas", label: "nas")],
                "a disabled machine is dropped and a missing label falls back to the id")
    }

    @Test func testCatalogRejectsATopLevelThatIsNotAnArray() {
        #expect(HerdrMachine.catalog(from: Data(#"{"machines":[]}"#.utf8)) == nil,
                "an object is not a machine list")
        #expect(HerdrMachine.catalog(from: Data()) == nil, "empty output is not a machine list")
        #expect(HerdrMachine.catalog(from: Data(#"[]"#.utf8)) == [],
                "an empty array is a valid, empty catalog")
    }

    // MARK: - Polling

    @Test func testPollsEveryMachineAndTagsEachAgent() {
        let runner = RemoteRunner()
        runner.setCatalog(.ok(#"[{"id":"mini","label":"Mini"},{"id":"studio","label":"Studio"}]"#))
        runner.setAgentList(machine: "mini", .ok(envelope(agents: [
            agentJSON(paneID: "w1:p2", status: "working"),
            agentJSON(paneID: "w1:p1", status: "idle"),
        ])))
        // A pane id that sorts before the mini ones: only the machine key can
        // put mini's agents first.
        runner.setAgentList(machine: "studio", .ok(envelope(agents: [
            agentJSON(paneID: "w0:p1", status: "blocked", workspace: "w0"),
        ])))
        let recorder = RemoteRecorder()
        let bridge = HerdrRemoteBridge(pollInterval: 3600,
                                       cliTimeout: 5,
                                       now: { remoteNow },
                                       locateBinary: { "/fake/herdr" },
                                       runner: runner.run)
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }

        #expect(waitUntil { recorder.snapshots.last?.agents.count == 3 },
                "both machines publish into one snapshot")
        let snapshot = recorder.snapshots.last
        #expect(snapshot?.agents.map { $0.machine?.id } == ["mini", "mini", "studio"],
                "every agent carries the machine it lives on")
        #expect(snapshot?.agents.map(\.paneID) == ["w1:p1", "w1:p2", "w0:p1"],
                "sorted by machine id, then pane id inside one machine")
        #expect(snapshot?.contactDate == remoteNow, "a successful list stamps the contact")
        #expect(recorder.onMain.allSatisfy { $0 }, "every snapshot lands on main")

        #expect(runner.calls.first == ["machine", "list", "--json"],
                "the cycle starts with the catalog")
        #expect(runner.agentCalls("mini") == [["--machine", "mini", "agent", "list"]],
                "mini is polled by id")
        #expect(runner.agentCalls("studio").count == 1, "studio is polled too")
    }

    @Test func testOneMachineKeepsItsAgentsForTwoFailuresThenDropsThem() {
        let runner = RemoteRunner()
        runner.setCatalog(.ok(#"[{"id":"mini","label":"Mini"},{"id":"studio","label":"Studio"}]"#))
        runner.setAgentList(machine: "mini", .ok(envelope(agents: [
            agentJSON(paneID: "w1:p1", status: "idle"),
            agentJSON(paneID: "w1:p2", status: "working"),
        ])))
        runner.setAgentList(machine: "studio", .ok(envelope(agents: [
            agentJSON(paneID: "w0:p1", status: "blocked", workspace: "w0"),
        ])))
        let recorder = RemoteRecorder()
        let bridge = HerdrRemoteBridge(pollInterval: 3600,
                                       cliTimeout: 5,
                                       now: { remoteNow },
                                       locateBinary: { "/fake/herdr" },
                                       runner: runner.run)
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }
        #expect(waitUntil { recorder.snapshots.last?.agents.count == 3 }, "both machines answered")

        runner.setAgentList(machine: "mini", .failed)
        bridge.refresh()
        #expect(waitUntil { recorder.snapshots.count >= 2 }, "the first failing cycle published")
        #expect(recorder.snapshots.last?.agents.count == 3,
                "one missed poll keeps the machine's agents")

        bridge.refresh()
        #expect(waitUntil { recorder.snapshots.count >= 3 }, "the second failing cycle published")
        #expect(recorder.snapshots.last?.agents.count == 3,
                "the second missed poll keeps them too")

        bridge.refresh()
        #expect(waitUntil { recorder.snapshots.count >= 4 }, "the third failing cycle published")
        #expect(recorder.snapshots.last?.agents.count == 1,
                "the third consecutive failure drops the machine's agents")

        runner.setAgentList(machine: "mini", .ok(envelope(agents: [
            agentJSON(paneID: "w1:p1", status: "idle"),
            agentJSON(paneID: "w1:p2", status: "working"),
        ])))
        bridge.refresh()
        #expect(waitUntil { recorder.snapshots.count >= 5 }, "the recovery cycle published")
        #expect(recorder.snapshots.last?.agents.count == 3, "a later success restores them")
    }

    @Test func testStopPublishesAnEmptySnapshotAndEndsPolling() {
        let runner = RemoteRunner()
        runner.setCatalog(.ok(#"[{"id":"mini","label":"Mini"}]"#))
        runner.setAgentList(machine: "mini", .ok(envelope(agents: [
            agentJSON(paneID: "w1:p1", status: "idle"),
        ])))
        let recorder = RemoteRecorder()
        let bridge = HerdrRemoteBridge(pollInterval: 3600,
                                       cliTimeout: 5,
                                       now: { remoteNow },
                                       locateBinary: { "/fake/herdr" },
                                       runner: runner.run)
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        #expect(waitUntil { recorder.snapshots.last?.agents.count == 1 }, "the machine was polled")

        bridge.stop()
        #expect(waitUntil { recorder.snapshots.last?.agents.isEmpty == true },
                "stop publishes an empty snapshot")
        #expect(recorder.snapshots.last?.contactDate == nil, "stop clears the contact")

        let settled = runner.calls.count
        bridge.refresh()
        usleep(200_000)
        #expect(runner.calls.count == settled, "a refresh after stop polls nothing")
    }

    @Test func testCatalogFailureKeepsThePreviousMachines() {
        let runner = RemoteRunner()
        runner.setCatalog(.ok(#"[{"id":"mini","label":"Mini"}]"#))
        runner.setAgentList(machine: "mini", .ok(envelope(agents: [
            agentJSON(paneID: "w1:p1", status: "idle"),
        ])))
        let recorder = RemoteRecorder()
        let bridge = HerdrRemoteBridge(pollInterval: 3600,
                                       cliTimeout: 5,
                                       now: { remoteNow },
                                       locateBinary: { "/fake/herdr" },
                                       runner: runner.run)
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }
        #expect(waitUntil { recorder.snapshots.last?.agents.count == 1 }, "the machine answered")

        let published = recorder.snapshots.count
        let polled = runner.agentCalls("mini").count
        runner.setCatalog(.failed)
        bridge.refresh()
        #expect(waitUntil { recorder.snapshots.count > published },
                "the failing catalog cycle published")
        #expect(recorder.snapshots.last?.agents.count == 1,
                "the previous machine keeps its agents")
        #expect(runner.agentCalls("mini").count == polled + 1,
                "the previous machine is polled exactly once more")
    }

    @Test func testRemovingAMachineFromTheCatalogDropsItsAgents() {
        let runner = RemoteRunner()
        runner.setCatalog(.ok(#"[{"id":"mini","label":"Mini"},{"id":"studio","label":"Studio"}]"#))
        runner.setAgentList(machine: "mini", .ok(envelope(agents: [
            agentJSON(paneID: "w1:p1", status: "idle"),
        ])))
        runner.setAgentList(machine: "studio", .ok(envelope(agents: [
            agentJSON(paneID: "w0:p1", status: "blocked", workspace: "w0"),
        ])))
        let recorder = RemoteRecorder()
        let bridge = HerdrRemoteBridge(pollInterval: 3600,
                                       cliTimeout: 5,
                                       now: { remoteNow },
                                       locateBinary: { "/fake/herdr" },
                                       runner: runner.run)
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }
        #expect(waitUntil { recorder.snapshots.last?.agents.count == 2 }, "both machines answered")

        let published = recorder.snapshots.count
        runner.setCatalog(.ok(#"[{"id":"mini","label":"Mini"}]"#))
        bridge.refresh()
        #expect(waitUntil { recorder.snapshots.count > published },
                "the shrinking catalog cycle published")
        #expect(recorder.snapshots.last?.agents.compactMap { $0.machine?.id } == ["mini"],
                "only the surviving machine's agents remain")
    }

    @Test func testMissingBinaryPollsNothing() {
        let runner = RemoteRunner()
        let recorder = RemoteRecorder()
        let bridge = HerdrRemoteBridge(pollInterval: 3600,
                                       cliTimeout: 5,
                                       now: { remoteNow },
                                       locateBinary: { nil },
                                       runner: runner.run)
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }
        bridge.refresh()
        usleep(200_000)
        #expect(runner.calls.isEmpty, "no CLI run happens without a binary")
        #expect(recorder.snapshots.isEmpty, "and nothing is published")
    }
}
