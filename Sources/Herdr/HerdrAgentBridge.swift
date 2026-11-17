import Foundation

/// One herdr agent reduced to what the chip and the jump path need.
struct HerdrAgentView: Equatable, Sendable {
    /// What the chip shows: the display name, else the agent name, else the
    /// stripped terminal title, else the pane id.
    let name: String
    let paneID: String
    /// The workspace the pane belongs to; `workspace.focus` needs it.
    let workspaceID: String
    let status: HerdrAgentStatus
    /// The directory the pane is in, preferring the foreground process's cwd.
    let cwd: String?
    /// The opencode session behind this pane, when herdr knows one. Used to
    /// drop the duplicate herdr entry for a session the opencode backend already
    /// tracks.
    let opencodeSessionID: String?
    /// The SSH machine this agent lives on; nil for the local herdr server.
    let machine: HerdrMachine?
}

/// The whole herdr contribution to the bar, as last seen.
struct HerdrSnapshot: Equatable, Sendable {
    /// Agents worth showing, sorted by pane id. Entries herdr reports with an
    /// unknown status or without a pane id are already gone.
    let agents: [HerdrAgentView]
    /// The last successful `agent.list`, or nil when herdr was never reached.
    let contactDate: Date?
}

/// Maps one API entry, or nil when it cannot be a chip target.
///
/// An unknown status is a state this client cannot reason about, and a missing
/// pane id has nothing to focus, so both are dropped instead of shown as a
/// nameless, unclickable entry.
func herdrView(from info: HerdrAgentInfo, machine: HerdrMachine?) -> HerdrAgentView? {
    guard !info.paneID.isEmpty, info.agentStatus != .unknown else { return nil }
    // Only an id can be matched against the opencode backend; a transcript path
    // is the agent's own private record and is not a session identifier.
    let sessionID: String? = info.agentSession.flatMap { reference in
        guard reference.source == "herdr:opencode", reference.kind == "id" else { return nil }
        return reference.value
    }
    return HerdrAgentView(name: info.displayAgent ?? info.agent ?? info.terminalTitleStripped ?? info.paneID,
                          paneID: info.paneID,
                          workspaceID: info.workspaceID,
                          status: info.agentStatus,
                          cwd: info.foregroundCwd ?? info.cwd,
                          opencodeSessionID: sessionID,
                          machine: machine)
}

/// Polls herdr and publishes the aggregated agent list.
///
/// herdr has no subscription for agent state that a ribbon backend can use, so
/// the bridge polls `agent.list` on a short interval and republishes only what
/// changed. A missing socket is not a failure: the locator watches for one, and
/// polling starts when the socket appears and stops when it goes away.
///
/// Threading: `onUpdate` and `onUnhealthy` are assigned on the main thread
/// before `start()`, and both are delivered on the main thread. Every mutable
/// field below is touched only from `queue`, so no lock is needed. The class is
/// deliberately not `Sendable`: the main thread owns the two closures and the
/// queue owns everything else, and neither crosses.
final class HerdrAgentBridge {
    /// Publishes every snapshot on the main thread. Repeated snapshots can
    /// arrive (a poll that finds the same agents republishes); the consumer is
    /// expected to ignore identical ones.
    var onUpdate: ((HerdrSnapshot) -> Void)?
    /// Fires on the main thread when a poll fails after an earlier success, or
    /// when the socket disappears. The consumer uses it to drop the herdr
    /// contribution until the next successful poll.
    var onUnhealthy: (() -> Void)?

    private let socketPath: URL
    /// Injected for tests; nil means "build a socket transport when the socket
    /// appears".
    private let injectedTransport: HerdrTransport?
    private let pollInterval: TimeInterval
    private let now: () -> Date
    private let queue = DispatchQueue(label: "local.ribbon.herdr.bridge")

    private var locator: HerdrServiceLocator?
    private var transport: HerdrTransport?
    private var timer: DispatchSourceTimer?
    private var running = false
    private var located = false
    /// Bumped whenever the watch is torn down or the socket moves, so a poll
    /// answer that lands late cannot write into a newer watch.
    private var generation = 0
    private var inFlight = false
    private var agents: [HerdrAgentView] = []
    private var contactDate: Date?
    /// Set once per unhealthy stretch so a socket that keeps failing reports
    /// once, not every poll interval.
    private var reportedUnhealthy = false
    /// Set once per failure stretch for the same reason: one error line, then
    /// one recovery line.
    private var loggedFailure = false

    init(socketPath: URL,
         transport: HerdrTransport? = nil,
         pollInterval: TimeInterval = Theme.Timing.herdrPollInterval,
         now: @escaping () -> Date = Date.init) {
        self.socketPath = socketPath
        self.injectedTransport = transport
        self.pollInterval = pollInterval
        self.now = now
    }

    deinit {
        timer?.cancel()
    }

    /// Starts the watch. Main thread only, and a no-op while already running.
    ///
    /// Nothing is polled until the locator reports a socket, so a server that
    /// starts later is picked up without a retry loop here.
    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            loggedFailure = false
            reportedUnhealthy = false
            Log.agent.notice("herdr bridge started")
            if locator == nil {
                locator = HerdrServiceLocator(socketPath: socketPath,
                                              onAppear: { [weak self] url in
                                                  self?.locatorAppeared(url)
                                              },
                                              onDisappear: { [weak self] in
                                                  self?.locatorDisappeared()
                                              })
            }
            locator?.start()
            agents = []
            contactDate = nil
            publish()
        }
    }

    /// Stops the watch. Main thread only, and idempotent.
    ///
    /// The published snapshot goes empty, so a consumer that only listens to
    /// `onUpdate` cannot keep showing agents from a stopped bridge.
    func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            generation += 1
            timer?.cancel()
            timer = nil
            inFlight = false
            locator?.stop()
            transport?.cancelAll()
            transport = nil
            located = false
            agents = []
            contactDate = nil
            loggedFailure = false
            reportedUnhealthy = false
            Log.agent.notice("herdr bridge stopped")
            publish()
        }
    }

    /// Polls immediately, so a chip tap can ask for fresh state.
    func refresh() {
        queue.async { [self] in
            guard running, located else { return }
            poll()
        }
    }

    /// Focuses one pane, fire and forget: a tap only needs the request sent, and
    /// a failure is logged without blocking the bar.
    ///
    /// `workspace.focus` goes first so herdr is showing the agent's workspace;
    /// `agent.focus` alone can land on a pane in a tab the user cannot see.
    func focus(workspaceID: String, paneID: String) {
        queue.async { [self] in
            guard running, let transport else { return }
            let workspace = HerdrRequest.workspaceFocus(workspaceID: workspaceID)
            transport.request(workspace.line) { [weak self] result in
                self?.logFocusFailure(result, workspaceID: workspaceID, paneID: paneID)
            }
            let agent = HerdrRequest.focus(paneID: paneID)
            transport.request(agent.line) { [weak self] result in
                self?.logFocusFailure(result, workspaceID: workspaceID, paneID: paneID)
            }
        }
    }

    // MARK: - Locator

    /// Runs on the locator's queue.
    private func locatorAppeared(_ url: URL) {
        queue.async { [weak self] in
            self?.handleAppear(url)
        }
    }

    /// Runs on the locator's queue.
    private func locatorDisappeared() {
        queue.async { [weak self] in
            self?.handleDisappear()
        }
    }

    private func handleAppear(_ url: URL) {
        guard running, !located else { return }
        located = true
        generation += 1
        transport = injectedTransport ?? HerdrSocketTransport(socketPath: url)
        startPolling()
    }

    /// Drops the transport and the published agents when the socket vanishes.
    ///
    /// The agents are cleared because they describe a server that is gone; a
    /// stale list would keep the chip lit for a herdr that is not running.
    private func handleDisappear() {
        guard running, located else { return }
        located = false
        generation += 1
        timer?.cancel()
        timer = nil
        inFlight = false
        transport?.cancelAll()
        transport = nil
        agents = []
        contactDate = nil
        publish()
        reportUnhealthy()
    }

    // MARK: - Polling

    private func startPolling() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: pollInterval)
        timer.setEventHandler { [weak self] in
            self?.poll()
        }
        timer.resume()
        self.timer = timer
    }

    private func poll() {
        guard running, located, !inFlight, let transport else { return }
        let request = HerdrRequest.agentList()
        inFlight = true
        let generation = self.generation
        let requestID = request.id
        transport.request(request.line) { [weak self] result in
            // Decoding is pure, so it happens where the line lands; only the
            // resulting value crosses onto the bridge queue.
            let decoded = result.flatMap { line in
                HerdrAgentListResponse.decode(Data(line.utf8), requestID: requestID)
            }
            self?.receive(decoded, generation: generation)
        }
    }

    /// Runs on the transport's queue; the hop keeps the bridge state on `queue`.
    private func receive(_ result: Result<[HerdrAgentInfo], HerdrTransportError>,
                         generation: Int) {
        queue.async { [weak self] in
            self?.handlePoll(result, generation: generation)
        }
    }

    private func handlePoll(_ result: Result<[HerdrAgentInfo], HerdrTransportError>,
                            generation: Int) {
        guard running, generation == self.generation else { return }
        inFlight = false
        switch result {
        case .success(let infos):
            agents = infos.compactMap { herdrView(from: $0, machine: nil) }.sorted { $0.paneID < $1.paneID }
            contactDate = now()
            if loggedFailure {
                loggedFailure = false
                log("herdr poll recovered")
                Log.agent.notice("herdr poll recovered")
            }
            reportedUnhealthy = false
            publish()
        case .failure(let error):
            logPollFailure(error)
            if contactDate != nil {
                reportUnhealthy()
            }
        }
    }

    /// One error line per failure stretch, like the other polled backends.
    ///
    /// The error text is not logged: it is diagnostic already in the file log,
    /// and an API message can quote the pane id it was given. The code is the
    /// actionable part (a fixable `invalid_request` versus a socket problem).
    private func logPollFailure(_ error: HerdrTransportError) {
        guard !loggedFailure else { return }
        loggedFailure = true
        switch error {
        case .api(let code, _):
            log("herdr poll failed code=\(code); keeping the last snapshot")
            Log.agent.error("herdr poll failed code=\(code, privacy: .public); keeping the last snapshot")
        case .transport(let reason):
            log("herdr poll failed (\(reason)); keeping the last snapshot")
            Log.agent.error("herdr poll failed; keeping the last snapshot")
        }
    }

    /// Reports the drop once per stretch, on the main thread.
    private func reportUnhealthy() {
        guard !reportedUnhealthy else { return }
        reportedUnhealthy = true
        DispatchQueue.main.async { [weak self] in
            self?.onUnhealthy?()
        }
    }

    private func logFocusFailure(_ result: Result<String, HerdrTransportError>,
                                 workspaceID: String,
                                 paneID: String) {
        guard case .failure(let error) = result else { return }
        switch error {
        case .api(let code, _):
            log("herdr focus failed workspace=\(workspaceID) pane=\(paneID) code=\(code)")
            Log.agent.error("herdr focus failed workspace=\(workspaceID, privacy: .public) pane=\(paneID, privacy: .public) code=\(code, privacy: .public)")
        case .transport(let reason):
            log("herdr focus failed workspace=\(workspaceID) pane=\(paneID) (\(reason))")
            Log.agent.error("herdr focus failed workspace=\(workspaceID, privacy: .public) pane=\(paneID, privacy: .public)")
        }
    }

    private func publish() {
        let snapshot = HerdrSnapshot(agents: agents, contactDate: contactDate)
        DispatchQueue.main.async { [weak self] in
            self?.onUpdate?(snapshot)
        }
    }
}
