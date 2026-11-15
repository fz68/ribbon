import Foundation
import Testing
import os
@testable import RibbonCore

// MARK: - Fixed inputs

private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

/// One agent object with the required fields plus whatever the test wants.
///
/// Built through `JSONSerialization` so a test never has to escape a quote: the
/// fixture is data, not source text.
private func agentJSON(paneID: String,
                       status: String,
                       agent: String? = nil,
                       cwd: String? = nil,
                       session: (source: String, kind: String, value: String)? = nil) -> String {
    var object: [String: Any] = [
        "terminal_id": "term_\(paneID)",
        "agent_status": status,
        "workspace_id": "w1",
        "tab_id": "w1:t1",
        "pane_id": paneID,
        "focused": false,
        "revision": 1,
    ]
    if let agent { object["agent"] = agent }
    if let cwd { object["cwd"] = cwd }
    if let session {
        object["agent_session"] = [
            "source": session.source,
            "agent": agent ?? "unknown",
            "kind": session.kind,
            "value": session.value,
        ]
    }
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

/// A successful `agent.list` answer that echoes the request's own id, the way
/// herdr does.
private func envelope(for request: String, agents: [String]) -> String {
    let id = echoedID(request)
    return #"{"id":"\#(id)","result":{"type":"agent_list","agents":[\#(agents.joined(separator: ","))]}}"#
}

private func echoedID(_ request: String) -> String {
    guard let data = request.data(using: .utf8),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let id = object["id"] as? String else {
        return "r1"
    }
    return id
}

// MARK: - Scripted transport

/// Answers requests from a script instead of a socket.
///
/// The responder runs synchronously on the caller's thread, which is what makes
/// the tests deterministic: the bridge has to be correct about hopping, not
/// lucky about timing.
private final class FakeHerdrTransport: HerdrTransport {
    typealias Responder = @Sendable (String) -> Result<String, HerdrTransportError>

    private struct State: Sendable {
        var requests: [String] = []
        var cancelled = 0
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

    func cancelAll() {
        state.withLock { $0.cancelled += 1 }
    }

    var requests: [String] { state.withLock { $0.requests } }
    var cancelledCount: Int { state.withLock { $0.cancelled } }
}

// MARK: - Recorders

/// Thread-safe record of every snapshot and unhealthy report, with the thread
/// each delivery landed on.
private final class BridgeRecorder: Sendable {
    private struct State: Sendable {
        var snapshots: [HerdrSnapshot] = []
        var snapshotOnMain: [Bool] = []
        var unhealthy = 0
        var unhealthyOnMain: [Bool] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func record(_ snapshot: HerdrSnapshot) {
        let onMain = Thread.isMainThread
        state.withLock { state in
            state.snapshots.append(snapshot)
            state.snapshotOnMain.append(onMain)
        }
    }

    func recordUnhealthy() {
        let onMain = Thread.isMainThread
        state.withLock { state in
            state.unhealthy += 1
            state.unhealthyOnMain.append(onMain)
        }
    }

    var snapshots: [HerdrSnapshot] { state.withLock { $0.snapshots } }
    var snapshotOnMain: [Bool] { state.withLock { $0.snapshotOnMain } }
    var unhealthy: Int { state.withLock { $0.unhealthy } }
    var unhealthyOnMain: [Bool] { state.withLock { $0.unhealthyOnMain } }
}

/// A settable clock, so a test can prove a poll republished a fresh contact.
private final class TestClock: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: fixedNow)

    var now: Date { state.withLock { $0 } }

    func advance(_ seconds: TimeInterval) {
        state.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

/// A one-shot stage the responder reads, so the script can change mid-test.
private final class Stage: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: 0)

    var value: Int { state.withLock { $0 } }
    func set(_ value: Int) { state.withLock { $0 = value } }
}

// MARK: - Helpers

/// Creates a socket file path in its own directory, so the bridge's locator sees
/// a present socket at start without ever touching the real herdr config.
private func makeSocketFile() throws -> URL {
    let directory = TestTemp.path("herdr-bridge-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let url = URL(fileURLWithPath: directory + "/herdr.sock")
    FileManager.default.createFile(atPath: url.path, contents: Data())
    return url
}

private func requestObject(_ line: String) -> [String: Any]? {
    guard let data = line.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

@Suite final class HerdrAgentBridgeTests {
    init() { _ = TestBootstrap.tempRoot }

    @Test func testPollPublishesAgentsOnMain() throws {
        let socket = try makeSocketFile()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            .success(envelope(for: line, agents: [
                agentJSON(paneID: "w8:p1", status: "done", agent: "opencode", cwd: "/repo/a",
                          session: (source: "herdr:opencode", kind: "id", value: "ses_a")),
                agentJSON(paneID: "w8:p2", status: "idle", agent: "pi"),
            ]))
        }
        let recorder = BridgeRecorder()
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 60,
                                      now: { fixedNow })
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }

        #expect(waitUntil { recorder.snapshots.contains { $0.agents.count == 2 } },
                "the first poll publishes both agents")
        let snapshot = try #require(recorder.snapshots.last { $0.agents.count == 2 })
        #expect(snapshot.agents.map(\.paneID) == ["w8:p1", "w8:p2"],
                "agents are ordered by pane id")
        #expect(snapshot.agents.map(\.name) == ["opencode", "pi"],
                "the name falls back from display_agent to agent")
        #expect(snapshot.agents.map(\.status) == [.done, .idle], "the statuses are kept")
        #expect(snapshot.agents.first?.cwd == "/repo/a", "the cwd is carried")
        #expect(snapshot.agents.first?.workspaceID == "w1", "the workspace is carried")
        #expect(snapshot.agents.first?.opencodeSessionID == "ses_a",
                "an opencode session id is exposed for the dedupe")
        #expect(snapshot.agents.last?.opencodeSessionID == nil,
                "an agent without a session reference has no session id")
        #expect(snapshot.contactDate == fixedNow, "a successful poll stamps the contact")
        #expect(recorder.snapshotOnMain.allSatisfy { $0 }, "every snapshot lands on main")

        let request = try #require(transport.requests.first)
        let object = try #require(requestObject(request))
        #expect(object["method"] as? String == "agent.list", "the poll asks for agent.list")
        #expect((object["params"] as? [String: Any])?.isEmpty == true, "the poll sends no params")
        #expect((object["id"] as? String)?.hasPrefix("ribbon-") == true,
                "the request carries a ribbon-prefixed id")
    }

    @Test func testDropsUntargetableAgentsAndKeepsPaneOrder() throws {
        let socket = try makeSocketFile()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            .success(envelope(for: line, agents: [
                agentJSON(paneID: "w8:p3", status: "working"),
                agentJSON(paneID: "", status: "blocked"),
                agentJSON(paneID: "w8:p1", status: "idle"),
                agentJSON(paneID: "w8:p2", status: "compacting"),
            ]))
        }
        let recorder = BridgeRecorder()
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 60,
                                      now: { fixedNow })
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }

        #expect(waitUntil { !recorder.snapshots.isEmpty && recorder.snapshots.last?.contactDate != nil },
                "the poll answered")
        let snapshot = try #require(recorder.snapshots.last)
        #expect(snapshot.agents.map(\.paneID) == ["w8:p1", "w8:p3"],
                "a pane without an id and an unknown status are dropped, the rest is sorted")
    }

    @Test func testPollFailureAfterSuccessReportsUnhealthyOncePerStretch() throws {
        let socket = try makeSocketFile()
        let stage = Stage()
        let clock = TestClock()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            guard stage.value == 0 else { return .failure(.transport("server gone")) }
            return .success(envelope(for: line, agents: [agentJSON(paneID: "w8:p1", status: "idle")]))
        }
        let recorder = BridgeRecorder()
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 60,
                                      now: { clock.now })
        bridge.onUpdate = { recorder.record($0) }
        bridge.onUnhealthy = { recorder.recordUnhealthy() }
        bridge.start()
        defer { bridge.stop() }

        #expect(waitUntil { recorder.snapshots.last?.agents.count == 1 },
                "the first poll succeeds")
        #expect(recorder.unhealthy == 0, "a healthy bridge reports nothing")

        stage.set(1)
        bridge.refresh()
        #expect(waitUntil { recorder.unhealthy == 1 },
                "a failure after a success reports unhealthy")
        #expect(recorder.unhealthyOnMain.allSatisfy { $0 },
                "the unhealthy report lands on main")

        // Another failed poll must not report again. (Two refreshes queued back
        // to back only produce one poll: the second sees the first in flight.)
        bridge.refresh()
        #expect(waitUntil { transport.requests.count >= 3 }, "the failing poll ran")
        #expect(recorder.unhealthy == 1, "a failing stretch reports once, not once per poll")

        // Recovery, then a new stretch: the report is armed again.
        stage.set(0)
        clock.advance(5)
        bridge.refresh()
        #expect(waitUntil { recorder.snapshots.last?.contactDate == fixedNow.addingTimeInterval(5) },
                "a later success republishes with a fresh contact")
        #expect(recorder.unhealthy == 1, "recovery does not report unhealthy")

        stage.set(1)
        clock.advance(5)
        bridge.refresh()
        #expect(waitUntil { recorder.unhealthy == 2 },
                "a failure after a recovery reports again")
    }

    @Test func testStopCancelsFurtherPolls() throws {
        let socket = try makeSocketFile()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            .success(envelope(for: line, agents: [agentJSON(paneID: "w8:p1", status: "idle")]))
        }
        let recorder = BridgeRecorder()
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 0.05,
                                      now: { fixedNow })
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()

        #expect(waitUntil { transport.requests.count >= 2 }, "the timer keeps polling")
        bridge.stop()
        // `stop()` is asynchronous by design, and the cancel lands with it.
        #expect(waitUntil { transport.cancelledCount >= 1 }, "stop cancels the transport")

        // Nothing may be polled once the stop has landed.
        usleep(150_000)
        let settled = transport.requests.count
        usleep(250_000)
        #expect(transport.requests.count == settled, "no poll after stop")
        #expect(waitUntil { recorder.snapshots.last?.agents.isEmpty == true },
                "stop publishes an empty snapshot")
        #expect(recorder.snapshots.last?.contactDate == nil, "stop clears the contact date")
    }

    @Test func testRefreshPollsImmediately() throws {
        let socket = try makeSocketFile()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            .success(envelope(for: line, agents: [agentJSON(paneID: "w8:p1", status: "idle")]))
        }
        let recorder = BridgeRecorder()
        // A minute-long interval proves the extra poll came from the refresh,
        // not from the timer.
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 60,
                                      now: { fixedNow })
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }

        #expect(waitUntil { recorder.snapshots.last?.agents.count == 1 }, "the socket is polled once")
        let afterFirstPoll = transport.requests.count
        bridge.refresh()
        #expect(waitUntil { transport.requests.count > afterFirstPoll },
                "refresh triggers a poll without waiting for the timer")
        #expect(recorder.snapshots.last?.agents.count == 1, "the refreshed snapshot is published")
    }

    @Test func testFocusSendsWorkspaceThenAgentFocus() throws {
        let socket = try makeSocketFile()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            // Both focus answers are refusals in this test: a failed focus must
            // be logged, not crash the bridge.
            if line.contains(".focus") {
                return .failure(.api(code: "not_found", message: "focus target not found"))
            }
            return .success(envelope(for: line, agents: [agentJSON(paneID: "w8:p1", status: "idle")]))
        }
        let recorder = BridgeRecorder()
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 60,
                                      now: { fixedNow })
        bridge.onUpdate = { recorder.record($0) }
        bridge.start()
        defer { bridge.stop() }
        #expect(waitUntil { recorder.snapshots.last?.agents.count == 1 }, "the bridge is up")

        bridge.focus(workspaceID: "w2", paneID: "w8:p1")
        #expect(waitUntil { transport.requests.filter { $0.contains(".focus") }.count == 2 },
                "both focus requests are sent")
        let focusLines = transport.requests.filter { $0.contains(".focus") }
        #expect(focusLines.count == 2, "one request per focus call, no retries")

        let workspaceObject = try #require(requestObject(focusLines[0]))
        #expect(workspaceObject["method"] as? String == "workspace.focus",
                "the workspace focus goes first")
        let workspaceParams = try #require(workspaceObject["params"] as? [String: Any])
        #expect(workspaceParams["workspace_id"] as? String == "w2",
                "the workspace focus names the workspace")
        #expect((workspaceObject["id"] as? String)?.hasPrefix("ribbon-") == true,
                "the workspace request carries a ribbon-prefixed id")

        let agentObject = try #require(requestObject(focusLines[1]))
        #expect(agentObject["method"] as? String == "agent.focus",
                "the agent focus follows the workspace focus")
        let agentParams = try #require(agentObject["params"] as? [String: Any])
        #expect(agentParams["target"] as? String == "w8:p1", "the target is the pane id")
        #expect((agentObject["id"] as? String)?.hasPrefix("ribbon-") == true,
                "the agent request carries a ribbon-prefixed id")

        // The bridge keeps working after the refused focus.
        #expect(waitUntil { transport.requests.contains { $0.contains("agent.list") } },
                "polling is unaffected by a failed focus")
    }

    @Test func testLosingTheSocketReportsUnhealthyAndClearsTheSnapshot() throws {
        let socket = try makeSocketFile()
        let transport = FakeHerdrTransport()
        transport.setResponder { line in
            .success(envelope(for: line, agents: [agentJSON(paneID: "w8:p1", status: "working")]))
        }
        let recorder = BridgeRecorder()
        let bridge = HerdrAgentBridge(socketPath: socket,
                                      transport: transport,
                                      pollInterval: 60,
                                      now: { fixedNow })
        bridge.onUpdate = { recorder.record($0) }
        bridge.onUnhealthy = { recorder.recordUnhealthy() }
        bridge.start()
        defer { bridge.stop() }
        #expect(waitUntil { recorder.snapshots.last?.agents.count == 1 }, "the socket is polled")

        try FileManager.default.removeItem(atPath: socket.path)
        #expect(waitUntil { recorder.unhealthy == 1 },
                "a vanished socket drops the herdr contribution")
        #expect(waitUntil { recorder.snapshots.last?.agents.isEmpty == true },
                "the vanished socket clears the published agents")
        #expect(recorder.snapshots.last?.contactDate == nil, "the vanished socket clears the contact")
        #expect(transport.cancelledCount >= 1, "the transport is cancelled with the socket")
    }
}
