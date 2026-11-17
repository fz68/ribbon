import Foundation
import Testing
@testable import RibbonCore

// The live capture from herdr 0.9.5 (protocol 22) in /tmp/herdr-probe, verbatim
// except for the pi title glyph: the JSON keeps its own `\u03c0` escape so this
// source stays ASCII, and the decoder is what turns it back into the glyph.
private let capturedAgentList = #"""
{"id":"r2","result":{"type":"agent_list","agents":[{"terminal_id":"term_66049edfa8ce85","agent":"opencode","terminal_title":"OC | Agent pane herdr support","terminal_title_stripped":"OC | Agent pane herdr support","agent_status":"done","screen_detection_skipped":true,"tokens":{"topic":"OC | Agent pane herdr support"},"agent_session":{"source":"herdr:opencode","agent":"opencode","kind":"id","value":"ses_e2255d946ffe5tirah4e7SoQqr"},"workspace_id":"w8","tab_id":"w8:t1","pane_id":"w8:p1","focused":false,"state_change_seq":5,"completion_seq":5,"cwd":"/Users/fanzhen/myprojects/ribbon","foreground_cwd":"/Users/fanzhen/myprojects/ribbon","revision":2},{"terminal_id":"term_6604a06f7c9726","agent":"pi","terminal_title":"\u03c0 - .ssh","terminal_title_stripped":"\u03c0 - .ssh","agent_status":"idle","screen_detection_skipped":true,"agent_session":{"source":"herdr:pi","agent":"pi","kind":"path","value":"/Users/fanzhen/.pi/agent/sessions/--Users-fanzhen-.ssh--/2026-11-15T05-36-02-812Z_01a1ddb4-98fc-7135-b703-a0f338cf4590.jsonl"},"workspace_id":"w8","tab_id":"w8:t2","pane_id":"w8:p2","focused":true,"state_change_seq":8,"completion_seq":8,"cwd":"/Users/fanzhen/.ssh","foreground_cwd":"/Users/fanzhen/.ssh","revision":1}]}}
"""#

/// One agent envelope with only the required fields, plus an optional tail of
/// extra members the caller wants appended.
private func agentList(_ status: String = "idle", tail: String = "") -> Data {
    let json = """
    {"id":"r1","result":{"type":"agent_list","agents":[{"terminal_id":"term_1",\
    "agent_status":"\(status)","workspace_id":"w1","tab_id":"w1:t1","pane_id":"w1:p1",\
    "focused":false,"revision":1\(tail)}]}}
    """
    return Data(json.utf8)
}

/// The status words herdr can send, plus two words it cannot.
///
/// Internal rather than private because it is an `@Test(arguments:)` parameter
/// type, and a private type cannot appear in a method signature.
struct HerdrStatusCase: Sendable, CustomTestStringConvertible {
    let raw: String
    let expected: HerdrAgentStatus
    var testDescription: String { "\(raw) -> \(expected.rawValue)" }
}

/// True when the result failed for a reason other than a server refusal.
private func isTransportFailure(_ result: Result<[HerdrAgentInfo], HerdrTransportError>) -> Bool {
    if case .failure(.transport) = result { return true }
    return false
}

@Test func testDecodesTheCapturedAgentList() throws {
    let agents = try HerdrAgentListResponse.decode(Data(capturedAgentList.utf8),
                                                   requestID: "r2").get()
    #expect(agents.count == 2, "the capture carries two agents")

    let opencode = try #require(agents.first)
    #expect(opencode.terminalID == "term_66049edfa8ce85", "the terminal id is decoded")
    #expect(opencode.agent == "opencode", "the detected agent is decoded")
    #expect(opencode.agentStatus == .done, "the done state is decoded")
    #expect(opencode.displayAgent == nil, "an omitted field stays nil")
    #expect(opencode.name == nil && opencode.title == nil, "omitted names stay nil")
    #expect(opencode.terminalTitleStripped == "OC | Agent pane herdr support",
            "the stripped terminal title is decoded")
    #expect(opencode.screenDetectionSkipped == true, "screen detection skips are decoded")
    #expect(opencode.agentSession == HerdrAgentRef(source: "herdr:opencode",
                                                  agent: "opencode",
                                                  kind: "id",
                                                  value: "ses_e2255d946ffe5tirah4e7SoQqr"),
            "the opencode session reference is decoded")
    #expect(opencode.workspaceID == "w8" && opencode.tabID == "w8:t1" && opencode.paneID == "w8:p1",
            "workspace, tab and pane ids are decoded")
    #expect(opencode.focused == false, "the focus flag is decoded")
    #expect(opencode.cwd == "/Users/fanzhen/myprojects/ribbon"
                && opencode.foregroundCwd == "/Users/fanzhen/myprojects/ribbon",
            "both working directories are decoded")
    #expect(opencode.stateChangeSeq == 5, "the state change sequence is decoded")
    #expect(opencode.revision == 2, "the revision is decoded")
    #expect(opencode.tokens?["topic"] == "OC | Agent pane herdr support",
            "the agent token map is decoded")

    let pi = try #require(agents.last)
    #expect(pi.agent == "pi", "the second agent is the pi pane")
    #expect(pi.agentStatus == .idle, "the idle state is decoded")
    #expect(pi.focused == true, "the focused pane is decoded")
    #expect(pi.terminalTitleStripped == "\u{03C0} - .ssh",
            "the pi title survives the unicode escape")
    #expect(pi.agentSession?.kind == "path", "a pi session is a transcript path")
    #expect(pi.agentSession?.value.hasPrefix("/Users/fanzhen/.pi/agent/sessions/") == true,
            "the transcript path is decoded verbatim")
    #expect(pi.tokens == nil, "the pi agent publishes no tokens")
}

@Test(arguments: [
    HerdrStatusCase(raw: "idle", expected: .idle),
    HerdrStatusCase(raw: "working", expected: .working),
    HerdrStatusCase(raw: "blocked", expected: .blocked),
    HerdrStatusCase(raw: "done", expected: .done),
    HerdrStatusCase(raw: "unknown", expected: .unknown),
    HerdrStatusCase(raw: "compacting", expected: .unknown),
    HerdrStatusCase(raw: "", expected: .unknown),
])
func testStatusWordDecoding(_ testCase: HerdrStatusCase) throws {
    // An unlisted word must not throw: one new state cannot take the whole
    // agent list down.
    let agents = try HerdrAgentListResponse.decode(agentList(testCase.raw), requestID: "r1").get()
    let agent = try #require(agents.first)
    #expect(agent.agentStatus == testCase.expected, "\(testCase.raw) maps to \(testCase.expected)")
}

@Test func testErrorEnvelopeBecomesAnAPIError() {
    let json = #"{"id":"r1","error":{"code":"pane_not_found","message":"pane w8:zzz not found"}}"#
    #expect(throws: HerdrTransportError.api(code: "pane_not_found",
                                            message: "pane w8:zzz not found")) {
        _ = try HerdrAgentListResponse.decode(Data(json.utf8), requestID: "r1").get()
    }
}

@Test func testMismatchedRequestIDIsATransportFailure() {
    // The connection is per request, so an answer for another id is not ours.
    let result = HerdrAgentListResponse.decode(agentList(), requestID: "r9")
    #expect(isTransportFailure(result), "a foreign id is rejected as a transport failure")
}

@Test func testNilRequestIDSkipsTheIDCheck() throws {
    // A one-shot process has exactly one request in flight, so its echoed id
    // cannot name someone else's answer.
    let agents = try HerdrAgentListResponse.decode(agentList(), requestID: nil).get()
    #expect(agents.count == 1, "an answer with any id decodes when no id was expected")
    #expect(isTransportFailure(HerdrAgentListResponse.decode(agentList(), requestID: "r9")),
            "a concrete id is still checked")
}

@Test func testMissingRequestIDIsTolerated() throws {
    let json = #"{"result":{"type":"agent_list","agents":[]}}"#
    let agents = try HerdrAgentListResponse.decode(Data(json.utf8), requestID: "r1").get()
    #expect(agents.isEmpty, "an answer without an id still decodes")
}

@Test func testNonAgentListResultIsATransportFailure() {
    // `pong` is a real answer to another method; taking it as an empty list
    // would silently blank the chip.
    let json = #"{"id":"r1","result":{"type":"pong","version":"0.9.5","protocol":22}}"#
    #expect(isTransportFailure(HerdrAgentListResponse.decode(Data(json.utf8), requestID: "r1")),
            "a non-agent-list result is not a success")
}

@Test func testMalformedLineIsATransportFailure() {
    #expect(isTransportFailure(HerdrAgentListResponse.decode(Data(#"{"id":"#.utf8), requestID: "r1")),
            "truncated JSON is a transport failure")
    #expect(isTransportFailure(HerdrAgentListResponse.decode(Data("not json".utf8), requestID: "r1")),
            "a non-JSON line is a transport failure")
}

@Test func testOmittedOptionalsDecodeAsNil() throws {
    let agents = try HerdrAgentListResponse.decode(agentList("working"), requestID: "r1").get()
    let agent = try #require(agents.first)
    #expect(agent.agent == nil, "an omitted agent is nil")
    #expect(agent.displayAgent == nil, "an omitted display_agent is nil")
    #expect(agent.name == nil, "an omitted name is nil")
    #expect(agent.title == nil, "an omitted title is nil")
    #expect(agent.terminalTitle == nil, "an omitted terminal_title is nil")
    #expect(agent.terminalTitleStripped == nil, "an omitted stripped title is nil")
    #expect(agent.screenDetectionSkipped == nil, "an omitted skip flag is nil")
    #expect(agent.agentSession == nil, "an omitted agent_session is nil")
    #expect(agent.cwd == nil, "an omitted cwd is nil")
    #expect(agent.foregroundCwd == nil, "an omitted foreground_cwd is nil")
    #expect(agent.stateChangeSeq == nil, "an omitted state_change_seq is nil")
    #expect(agent.tokens == nil, "an omitted token map is nil")
}

@Test func testNullAndAbsentOptionalsAreEquivalent() throws {
    // herdr omits absent fields, but an explicit null must not decode differently.
    let nullTail = #","agent":null,"display_agent":null,"name":null,"title":null,"#
        + #""terminal_title":null,"terminal_title_stripped":null,"screen_detection_skipped":null,"#
        + #""agent_session":null,"cwd":null,"foreground_cwd":null,"state_change_seq":null,"tokens":null"#
    let omitted = try HerdrAgentListResponse.decode(agentList("idle"), requestID: "r1").get()
    let withNulls = try HerdrAgentListResponse.decode(agentList("idle", tail: nullTail),
                                                      requestID: "r1").get()
    #expect(omitted == withNulls, "explicit nulls decode exactly like absent fields")
}
