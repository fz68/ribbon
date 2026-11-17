import Foundation
import Testing
import os
@testable import RibbonCore

// MARK: - Fixtures

/// One herdr agent as the merge and the jump path see it, without an API decode.
private func herdrAgent(paneID: String,
                        workspaceID: String = "w1",
                        status: HerdrAgentStatus,
                        sessionID: String? = nil,
                        machine: HerdrMachine? = nil) -> HerdrAgentView {
    HerdrAgentView(name: paneID,
                   paneID: paneID,
                   workspaceID: workspaceID,
                   status: status,
                   cwd: "/repo/\(paneID)",
                   opencodeSessionID: sessionID,
                   machine: machine)
}

private func herdrSnapshot(_ agents: [HerdrAgentView]) -> HerdrSnapshot {
    HerdrSnapshot(agents: agents, contactDate: Date(timeIntervalSince1970: 1_700_000_000))
}

/// One opencode snapshot with everything the tap path reads, quiet by default.
private func opencodeSnapshot(chip: AgentChipState,
                              visible: Bool = true,
                              triage: [AgentCardTarget] = [],
                              formTriage: [AgentCardTarget] = [],
                              jump: AgentJumpTarget? = nil,
                              pendingJump: AgentJumpTarget? = nil,
                              sessionIDs: Set<String> = []) -> AgentSnapshot {
    AgentSnapshot(chip: chip,
                  visible: visible,
                  triage: triage,
                  formTriage: formTriage,
                  jump: jump,
                  pendingJump: pendingJump,
                  interrupt: nil,
                  sessionIDs: sessionIDs)
}

private func permission(sessionID: String, requestID: String) -> AgentCardTarget {
    AgentCardTarget(sessionID: sessionID,
                    requestID: requestID,
                    shortName: "repo",
                    position: 1,
                    total: 1,
                    directory: "/repo/a")
}

// MARK: - Scripted transport

/// Answers requests from a script instead of a socket, and records every line.
///
/// Same shape as the one in `HerdrAgentBridgeTests` (file-private there): the
/// responder runs synchronously on the caller's thread, so the bridge's own
/// queueing is what the assertions see.
private final class FakeHerdrTransport: HerdrTransport {
    typealias Responder = @Sendable (String) -> Result<String, HerdrTransportError>

    private struct State: Sendable {
        var requests: [String] = []
        var responder: Responder = { _ in .failure(.transport("no script")) }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setResponder(_ responder: @escaping Responder) {
        state.withLock { $0.responder = responder }
    }

    func request(_ line: String,
                 completion: @escaping @Sendable (Result<String, HerdrTransportError>) -> Void) {
        let responder = state.withLock { state -> Responder in
            state.requests.append(line)
            return state.responder
        }
        completion(responder(line))
    }

    func cancelAll() {}

    var requests: [String] { state.withLock { $0.requests } }
}

// MARK: - Hermetic helpers

/// A socket path in its own directory, so the bridge's locator sees a present
/// socket without touching the real herdr config.
private func makeSocketFile() throws -> URL {
    let directory = TestTemp.path("herdr-chip-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let url = URL(fileURLWithPath: directory + "/herdr.sock")
    FileManager.default.createFile(atPath: url.path, contents: Data())
    return url
}

private func requestObject(_ line: String) -> [String: Any]? {
    guard let data = line.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func echoedID(_ request: String) -> String {
    requestObject(request)?["id"] as? String ?? "r1"
}

/// One agent object with the required fields, shaped like herdr's answer.
private func agentJSON(paneID: String,
                       workspaceID: String = "w1",
                       status: String,
                       session: (source: String, kind: String, value: String)? = nil) -> String {
    var object: [String: Any] = [
        "terminal_id": "term_\(paneID)",
        "agent_status": status,
        "workspace_id": workspaceID,
        "tab_id": "\(workspaceID):t1",
        "pane_id": paneID,
        "focused": false,
        "revision": 1,
    ]
    if let session {
        object["agent_session"] = [
            "source": session.source,
            "agent": "opencode",
            "kind": session.kind,
            "value": session.value,
        ]
    }
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

private func envelope(for request: String, agents: [String]) -> String {
    #"{"id":"\#(echoedID(request))","result":{"type":"agent_list","agents":[\#(agents.joined(separator: ","))]}}"#
}

/// A CLI result that makes every lookup fail, so a jump degrades to app-only.
private func failedRun() -> ProcessResult {
    ProcessResult(status: 1, stdout: Data(), timedOut: false, launchError: nil)
}

// MARK: - Suite

@MainActor @Suite(.serialized) final class TouchBarHerdrChipTests {
    init() { _ = TestBootstrap.tempRoot }

    // MARK: - Merge wiring

    @Test func testHerdrWorkingAloneLightsTheBusyChip() {
        let controller = TouchBarController()
        defer { controller.shutdown() }

        controller.applyHerdrUpdate(herdrSnapshot([herdrAgent(paneID: "w1:p1", status: .working)]))

        #expect(controller.agentState == .busy(count: 1),
                "one working herdr agent is one busy reason, even with no opencode snapshot")
        #expect(controller.agentVisible, "the chip shows although opencode has nothing")
        #expect(controller.agentChip.isHidden == false, "a visible chip is not collapsed")
        #expect(controller.herdrDelta?.workingCount == 1, "the merge counted the agent")
    }

    @Test func testUnhealthyDropsTheContribution() {
        let controller = TouchBarController()
        defer { controller.shutdown() }
        controller.applyHerdrUpdate(herdrSnapshot([herdrAgent(paneID: "w1:p1", status: .working)]))
        #expect(controller.herdrDelta != nil, "a healthy poll contributes")

        controller.applyHerdrUnhealthy()

        #expect(controller.herdrDelta == nil, "an unhealthy herdr contributes nothing")
        #expect(controller.agentState == .off, "nothing is left to show")
        #expect(controller.agentVisible == false, "the chip collapses")
    }

    @Test func testHostedOpencodeSessionCountsOnce() {
        let controller = TouchBarController()
        defer { controller.shutdown() }
        controller.applyAgentUpdate(snapshot: opencodeSnapshot(chip: .busy(count: 1),
                                                               sessionIDs: ["ses_a"]))
        let hosted = herdrAgent(paneID: "w1:p1", status: .working, sessionID: "ses_a")
        let unhosted = herdrAgent(paneID: "w1:p2", status: .working)

        controller.applyHerdrUpdate(herdrSnapshot([hosted, unhosted]))

        #expect(controller.agentState == .busy(count: 2),
                "opencode's one plus the unhosted herdr agent; the hosted one is not counted twice")
        #expect(controller.herdrDelta?.hostedOpencodeAgents == [hosted],
                "the hosted session stays exposed for jump routing")
        #expect(controller.herdrDelta?.workingCount == 1,
                "the hosted agent adds nothing to the count")
    }

    @Test func testRemoteSnapshotMergesWithTheLocalOne() {
        let controller = TouchBarController()
        defer { controller.shutdown() }
        let machine = HerdrMachine(id: "mini", label: "mini")

        controller.applyHerdrUpdate(herdrSnapshot([herdrAgent(paneID: "w1:p1", status: .working)]))
        controller.applyHerdrRemoteUpdate(herdrSnapshot([
            herdrAgent(paneID: "w1:p2", status: .working, machine: machine),
        ]))

        #expect(controller.agentState == .busy(count: 2), "the two sources add up")
        #expect(controller.herdrDelta?.workingCount == 2, "both agents are counted")
        #expect(controller.herdrDelta?.jumpTargets.contains {
                    $0.machine == machine && $0.paneID == "w1:p2"
                } == true,
                "the remote agent keeps its machine for the jump")
    }

    @Test func testLocalUnhealthyKeepsTheRemoteContribution() {
        let controller = TouchBarController()
        defer { controller.shutdown() }
        let machine = HerdrMachine(id: "mini", label: "mini")
        controller.applyHerdrUpdate(herdrSnapshot([herdrAgent(paneID: "w1:p1", status: .working)]))
        controller.applyHerdrRemoteUpdate(herdrSnapshot([
            herdrAgent(paneID: "w1:p2", status: .working, machine: machine),
        ]))
        #expect(controller.agentState == .busy(count: 2), "both sources contribute")

        controller.applyHerdrUnhealthy()

        #expect(controller.agentState == .busy(count: 1), "only the remote agent remains")
        #expect(controller.herdrDelta != nil, "the remote contribution survives")
        #expect(controller.agentVisible, "the chip stays visible for the remote agent")
    }

    @Test func testDisablingHerdrFallsBackToOpencodeOnly() {
        let controller = TouchBarController()
        defer { controller.shutdown() }
        controller.applyAgentUpdate(snapshot: opencodeSnapshot(chip: .busy(count: 1),
                                                               sessionIDs: ["ses_a"]))
        controller.applyHerdrUpdate(herdrSnapshot([
            herdrAgent(paneID: "w1:p1", status: .working, sessionID: "ses_a"),
            herdrAgent(paneID: "w1:p2", status: .working),
        ]))
        #expect(controller.agentState == .busy(count: 2), "both backends contribute before the switch")

        controller.applyHerdrEnabled(false)

        #expect(controller.herdrBridge == nil, "disabling stops the watch")
        #expect(controller.herdrRemoteBridge == nil, "disabling stops the remote watch")
        #expect(controller.herdrRemoteSnapshot == nil, "disabling drops the remote snapshot")
        #expect(controller.herdrDelta == nil, "disabling drops the contribution")
        #expect(controller.agentState == .busy(count: 1), "only the opencode count remains")
    }

    // MARK: - Tap precedence

    @Test func testTapOpensTheOpencodeCardFirst() {
        let controller = TouchBarController()
        defer { controller.shutdown() }
        let waiting = permission(sessionID: "ses_a", requestID: "per_1")
        controller.applyAgentUpdate(snapshot: opencodeSnapshot(chip: .awaiting(count: 1),
                                                               triage: [waiting],
                                                               sessionIDs: ["ses_a"]))
        controller.applyHerdrUpdate(herdrSnapshot([herdrAgent(paneID: "w1:p3", status: .blocked)]))

        controller.handleAgentChipTap()

        #expect(controller.agentCardMachine.target?.kind == .permission,
                "a waiting permission outranks the blocked herdr agent")
        #expect(controller.agentCardMachine.target?.requestID == "per_1",
                "the card locked the permission, not the herdr pane")
        #expect(controller.agentCard.isHidden == false, "the card is shown")
    }

    @Test func testTapOpensTheHerdrBlockedCard() {
        let controller = TouchBarController()
        defer { controller.shutdown() }
        let blocked = herdrAgent(paneID: "w1:p3", status: .blocked)
        controller.applyAgentUpdate(snapshot: opencodeSnapshot(chip: .idle, sessionIDs: ["ses_a"]))
        controller.applyHerdrUpdate(herdrSnapshot([blocked]))

        controller.handleAgentChipTap()

        #expect(controller.agentCardMachine.target?.kind == .herdr(blocked),
                "a blocked herdr agent opens its own status-only card")
        #expect(controller.agentCard.isHidden == false, "the card is shown")
    }

    // The jump-routing test lives in `TouchBarHerdrJumpTests` below: it needs the
    // main queue free to receive the bridge's publish and the activation hop.
}

/// Routing of a chip tap at a session herdr hosts.
///
/// Not a main-actor suite on purpose: a main-actor body blocks the main queue
/// for its whole run, and both halves of this test arrive there (the bridge
/// publishes on main, the jump's terminal activation hops to main). Every
/// controller touch is funnelled through `DispatchQueue.main.sync`, so the
/// controller is still only ever used on the main thread.
@Suite(.serialized) final class TouchBarHerdrJumpTests {
    init() { _ = TestBootstrap.tempRoot }

    @Test func testTapOnAHostedSessionRoutesThroughHerdr() throws {
        let socket = try makeSocketFile()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            guard !line.contains(".focus") else {
                return .success(#"{"id":"\#(echoedID(line))","result":{}}"#)
            }
            return .success(envelope(for: line, agents: [
                agentJSON(paneID: "w1:p1", workspaceID: "w1", status: "working",
                          session: (source: "herdr:opencode", kind: "id", value: "ses_a")),
            ]))
        }

        var built: TouchBarController?
        DispatchQueue.main.sync { built = TouchBarController() }
        let controller = try #require(built)
        defer { DispatchQueue.main.async { controller.shutdown() } }

        let polled = Box<[String]>()
        let activations = Box(0)
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 60,
                                      now: { Date(timeIntervalSince1970: 1_700_000_000) })
        DispatchQueue.main.sync {
            // The debounced first refresh would spawn the workspace CLI.
            controller.pendingRefresh?.cancel()
            // Every lookup fails, so the jump takes the app-only branch and the
            // tap never spawns a CLI.
            controller.weztermLocator = WeztermLocator(runner: { _, _, _ in failedRun() },
                                                       processRunner: { _, _, _ in failedRun() },
                                                       isExecutable: { _ in false },
                                                       onPath: { nil })
            controller.terminalActivation = { activations.bump() }
            controller.applyAgentUpdate(snapshot: opencodeSnapshot(
                chip: .busy(count: 1),
                jump: AgentJumpTarget(sessionID: "ses_a", shortName: "repo", directory: ""),
                sessionIDs: ["ses_a"]
            ))
            controller.herdrBridge = bridge
            bridge.onUpdate = { [weak controller] snapshot in
                controller?.applyHerdrUpdate(snapshot)
                polled.store(snapshot.agents.map(\.paneID))
            }
            bridge.start()
        }

        #expect(waitUntil { polled.value == ["w1:p1"] },
                "the poll lands on the controller as a hosted opencode agent")

        DispatchQueue.main.sync { controller.handleAgentChipTap() }

        #expect(waitUntil { transport.requests.filter { $0.contains(".focus") }.count == 2 },
                "the tap routes through herdr instead of only raising the terminal")
        let focusLines = transport.requests.filter { $0.contains(".focus") }
        let workspaceObject = try #require(focusLines.first.flatMap(requestObject))
        let workspaceParams = try #require(workspaceObject["params"] as? [String: Any])
        #expect(workspaceObject["method"] as? String == "workspace.focus",
                "the workspace focus goes first")
        #expect(workspaceParams["workspace_id"] as? String == "w1",
                "the workspace is the hosted agent's")
        let agentObject = try #require(focusLines.count > 1 ? requestObject(focusLines[1]) : nil)
        let agentParams = try #require(agentObject["params"] as? [String: Any])
        #expect(agentObject["method"] as? String == "agent.focus",
                "the pane focus follows the workspace focus")
        #expect(agentParams["target"] as? String == "w1:p1", "the target is the hosted pane")

        #expect(waitUntil { activations.value == 1 },
                "the app-only fallback raises the terminal")
        #expect(activations.value == 1, "the activation runs exactly once")
    }
}
