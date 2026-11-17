import Foundation

/// The agent states herdr reports in `agent_status`.
///
/// These five words are the whole protocol vocabulary (herdr 0.9.5, protocol
/// 22). Decoding never fails on an unknown word: `HerdrAgentInfo` maps anything
/// it does not recognise to `.unknown`, so a state added by a future herdr build
/// cannot blind the whole list. `.unknown` entries are dropped before they reach
/// a chip, because a pane with no usable state is not a jump target.
enum HerdrAgentStatus: String, Codable, Sendable, Equatable {
    case idle
    case working
    case blocked
    case done
    case unknown
}

/// The session handle an agent exposes for itself.
///
/// `kind` is `"id"` for a session identifier the agent can be reopened by
/// (opencode's `ses_...`) and `"path"` for a transcript file (pi). `source`
/// names the integration that produced it, e.g. `herdr:opencode`.
struct HerdrAgentRef: Codable, Sendable, Equatable {
    let source: String
    let agent: String
    let kind: String
    let value: String
}

/// One agent as `agent.list` reports it.
///
/// herdr omits an absent optional field instead of sending null, and it grows
/// new fields without a protocol bump (the captures carry `completion_seq`,
/// which no client needs), so the type only names what it consumes and lets
/// `Decodable` ignore the rest.
struct HerdrAgentInfo: Codable, Sendable, Equatable {
    /// Opaque terminal identity. Always present.
    let terminalID: String
    /// The agent program herdr detected in the pane, e.g. "opencode".
    let agent: String?
    /// The user-facing name for the agent program, when herdr has one.
    let displayAgent: String?
    /// A pane name the user assigned.
    let name: String?
    /// The agent's own window title.
    let title: String?
    /// The terminal's title as reported by the pane.
    let terminalTitle: String?
    /// `terminalTitle` with herdr's decorations removed.
    let terminalTitleStripped: String?
    /// Always present; an unrecognised word decodes as `.unknown`.
    let agentStatus: HerdrAgentStatus
    /// True when herdr skipped screen detection for this pane.
    let screenDetectionSkipped: Bool?
    /// The agent's own session handle, when it exposes one.
    let agentSession: HerdrAgentRef?
    let workspaceID: String
    let tabID: String
    let paneID: String
    let focused: Bool
    /// The pane's working directory.
    let cwd: String?
    /// The foreground process's working directory, which follows a `cd` the
    /// agent ran without herdr moving the pane.
    let foregroundCwd: String?
    /// Bumped on every state change; herdr omits it until the first one.
    let stateChangeSeq: UInt64?
    /// Always present; bumped whenever the record is rewritten.
    let revision: UInt64
    /// Free-form key/value metadata the agent publishes through herdr.
    let tokens: [String: String]?

    private enum CodingKeys: String, CodingKey {
        case terminalID = "terminal_id"
        case agent
        case displayAgent = "display_agent"
        case name
        case title
        case terminalTitle = "terminal_title"
        case terminalTitleStripped = "terminal_title_stripped"
        case agentStatus = "agent_status"
        case screenDetectionSkipped = "screen_detection_skipped"
        case agentSession = "agent_session"
        case workspaceID = "workspace_id"
        case tabID = "tab_id"
        case paneID = "pane_id"
        case focused
        case cwd
        case foregroundCwd = "foreground_cwd"
        case stateChangeSeq = "state_change_seq"
        case revision
        case tokens
    }

    /// Decodes one agent, tolerating a status word the protocol does not list.
    ///
    /// `HerdrAgentStatus` is a `RawRepresentable` enum, so the synthesized
    /// decode would reject an unknown word and take the whole list down with it.
    /// The raw string is read first and folded into `.unknown` instead.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        terminalID = try container.decode(String.self, forKey: .terminalID)
        agent = try container.decodeIfPresent(String.self, forKey: .agent)
        displayAgent = try container.decodeIfPresent(String.self, forKey: .displayAgent)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        terminalTitle = try container.decodeIfPresent(String.self, forKey: .terminalTitle)
        terminalTitleStripped = try container.decodeIfPresent(String.self, forKey: .terminalTitleStripped)
        let rawStatus = try container.decode(String.self, forKey: .agentStatus)
        agentStatus = HerdrAgentStatus(rawValue: rawStatus) ?? .unknown
        screenDetectionSkipped = try container.decodeIfPresent(Bool.self, forKey: .screenDetectionSkipped)
        agentSession = try container.decodeIfPresent(HerdrAgentRef.self, forKey: .agentSession)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        tabID = try container.decode(String.self, forKey: .tabID)
        paneID = try container.decode(String.self, forKey: .paneID)
        focused = try container.decode(Bool.self, forKey: .focused)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        foregroundCwd = try container.decodeIfPresent(String.self, forKey: .foregroundCwd)
        stateChangeSeq = try container.decodeIfPresent(UInt64.self, forKey: .stateChangeSeq)
        revision = try container.decode(UInt64.self, forKey: .revision)
        tokens = try container.decodeIfPresent([String: String].self, forKey: .tokens)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(terminalID, forKey: .terminalID)
        try container.encodeIfPresent(agent, forKey: .agent)
        try container.encodeIfPresent(displayAgent, forKey: .displayAgent)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(terminalTitle, forKey: .terminalTitle)
        try container.encodeIfPresent(terminalTitleStripped, forKey: .terminalTitleStripped)
        try container.encode(agentStatus, forKey: .agentStatus)
        try container.encodeIfPresent(screenDetectionSkipped, forKey: .screenDetectionSkipped)
        try container.encodeIfPresent(agentSession, forKey: .agentSession)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encode(tabID, forKey: .tabID)
        try container.encode(paneID, forKey: .paneID)
        try container.encode(focused, forKey: .focused)
        try container.encodeIfPresent(cwd, forKey: .cwd)
        try container.encodeIfPresent(foregroundCwd, forKey: .foregroundCwd)
        try container.encodeIfPresent(stateChangeSeq, forKey: .stateChangeSeq)
        try container.encode(revision, forKey: .revision)
        try container.encodeIfPresent(tokens, forKey: .tokens)
    }
}

/// Everything a request to herdr can fail with.
///
/// The split is what the caller reacts to: `.transport` is the socket itself
/// (no server, timeout, a line this client cannot read), and `.api` is a
/// well-formed refusal from a live server, carrying herdr's own error code.
enum HerdrTransportError: Error, Equatable, Sendable {
    case transport(String)
    case api(code: String, message: String)
}

/// The one-line envelope herdr answers a request with.
///
/// A success carries `{"id":..,"result":{..}}`, a failure carries
/// `{"id":..,"error":{"code":..,"message":..}}`. The id is echoed back, but a
/// missing id is tolerated (the connection is per request, so there is nothing
/// else the answer could belong to); a mismatched id is not.
struct HerdrAgentListResponse: Decodable {
    /// The `result` body of a success.
    struct Payload: Decodable {
        let type: String
        /// Absent on a result that is not an agent list; `decode` never reads it
        /// in that case.
        let agents: [HerdrAgentInfo]?
    }

    /// The `error` body of a failure.
    struct Failure: Decodable {
        let code: String
        let message: String
    }

    let id: String?
    let result: Payload?
    let error: Failure?

    /// Turns one response line into a list of agents or a transport error.
    ///
    /// Only `result.type == "agent_list"` is a success: the socket carries other
    /// result shapes (`pong`, `agent_info`, ...), and treating one of those as an
    /// empty list would silently clear the chip. A nil `requestID` skips the id
    /// check, because a one-shot process can only answer its own request.
    static func decode(_ data: Data,
                       requestID: String?) -> Result<[HerdrAgentInfo], HerdrTransportError> {
        let response: HerdrAgentListResponse
        do {
            response = try JSONDecoder().decode(HerdrAgentListResponse.self, from: data)
        } catch {
            return .failure(.transport("malformed response"))
        }
        if let requestID, let id = response.id, id != requestID {
            return .failure(.transport("response id mismatch"))
        }
        if let failure = response.error {
            return .failure(.api(code: failure.code, message: failure.message))
        }
        guard let result = response.result else {
            return .failure(.transport("response without result or error"))
        }
        guard result.type == "agent_list" else {
            return .failure(.transport("unexpected result type"))
        }
        guard let agents = result.agents else {
            return .failure(.transport("agent list without agents"))
        }
        return .success(agents)
    }
}
