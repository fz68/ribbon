import Foundation

/// One saved herdr SSH machine, as `herdr machine list --json` reports it.
///
/// `label` is what the user named the machine; `id` is what `--machine` takes.
/// A machine the user disabled is dropped here, because polling it would be a
/// request the user already turned off.
struct HerdrMachine: Equatable, Sendable {
    let id: String
    let label: String

    /// Decodes the CLI's JSON array, or nil when the top level is not one.
    ///
    /// Entries without an id cannot be polled, so they are skipped; a missing
    /// label falls back to the id so the chip always has something to show.
    static func catalog(from data: Data) -> [HerdrMachine]? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let entries = object as? [[String: Any]] else {
            return nil
        }
        var seen: Set<String> = []
        return entries.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            guard entry["enabled"] as? Bool != false else { return nil }
            // A duplicate would poll the same machine twice.
            guard seen.insert(id).inserted else { return nil }
            return HerdrMachine(id: id, label: entry["label"] as? String ?? id)
        }
    }
}

/// Polls the saved herdr SSH machines through the herdr CLI.
///
/// The remote machines expose no socket a ribbon backend can speak to, so each
/// poll shells out to `herdr --machine <id> agent list`. That costs far more
/// than the local socket: the interval is slower, and one cycle waits for every
/// machine before publishing once.
///
/// Threading: `onUpdate` is assigned on the main thread before `start()`, and
/// every mutable field below is touched only from `queue`, so no lock is
/// needed. Focus runs on its own serial queue. The class is deliberately not
/// `Sendable`, like `HerdrAgentBridge`.
final class HerdrRemoteBridge {
    /// Publishes every snapshot on the main thread. Repeated identical
    /// snapshots can arrive; the consumer is expected to ignore them.
    var onUpdate: ((HerdrSnapshot) -> Void)?

    private let pollInterval: TimeInterval
    private let cliTimeout: TimeInterval
    private let now: () -> Date
    private let locateBinary: () -> String?
    private let runner: (_ executable: String, _ arguments: [String], _ timeout: TimeInterval,
                         _ completion: @escaping (ProcessResult) -> Void) -> Void
    private let queue = DispatchQueue(label: "local.ribbon.herdr.remote")
    private let focusQueue = DispatchQueue(label: "local.ribbon.herdr.remote.focus")
    /// One gate for every focus failure: a dead machine would otherwise log on
    /// every tap.
    private let focusThrottle = ThrottledLogger()

    private var timer: DispatchSourceTimer?
    private var running = false
    /// Bumped when the bridge stops, so a CLI answer that lands late cannot
    /// write into a newer run.
    private var generation = 0
    private var cycleInFlight = false
    private var machines: [HerdrMachine] = []
    /// Agents per machine id, each list in pane-id order.
    private var agents: [String: [HerdrAgentView]] = [:]
    /// Consecutive failures per machine id.
    private var failures: [String: Int] = [:]
    /// Machines already reported in their current failure stretch.
    private var failedMachines: Set<String> = []
    /// The last successful `agent list` from any machine.
    private var contactDate: Date?
    /// Set once per stretch for each failure source.
    private var loggedMissingBinary = false
    private var loggedCatalogFailure = false

    init(pollInterval: TimeInterval = Theme.Timing.herdrRemotePollInterval,
         cliTimeout: TimeInterval = Theme.Timing.herdrRemoteTimeout,
         now: @escaping () -> Date = Date.init,
         locateBinary: @escaping () -> String? = { ToolLocator.find("herdr", searchPATH: true) },
         runner: @escaping (_ executable: String, _ arguments: [String], _ timeout: TimeInterval,
                            _ completion: @escaping (ProcessResult) -> Void) -> Void = HerdrRemoteBridge.spawn) {
        self.pollInterval = pollInterval
        self.cliTimeout = cliTimeout
        self.now = now
        self.locateBinary = locateBinary
        self.runner = runner
    }

    deinit {
        timer?.cancel()
    }

    /// Starts polling. Main thread only, and a no-op while already running.
    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            Log.agent.notice("herdr remote bridge started")
            startPolling()
        }
    }

    /// Stops polling and publishes an empty snapshot. Main thread only, and
    /// idempotent.
    func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            generation += 1
            timer?.cancel()
            timer = nil
            cycleInFlight = false
            machines = []
            agents = [:]
            failures = [:]
            failedMachines = []
            contactDate = nil
            loggedMissingBinary = false
            loggedCatalogFailure = false
            Log.agent.notice("herdr remote bridge stopped")
            publish()
        }
    }

    /// Runs one cycle now; no-op while a cycle is already in flight.
    func refresh() {
        queue.async { [self] in
            guard running else { return }
            cycle()
        }
    }

    /// Focuses one pane on its machine, fire and forget. The workspace focus
    /// goes first for the same reason as the local path: `agent.focus` alone
    /// can land on a pane in a tab the user cannot see.
    func focus(machine: HerdrMachine, workspaceID: String, paneID: String) {
        focusQueue.async { [self] in
            guard let executable = locateBinary() else {
                focusThrottle.emit("herdr remote focus skipped: herdr not found")
                return
            }
            runFocus(executable, ["--machine", machine.id, "workspace", "focus", workspaceID],
                     machine: machine)
            runFocus(executable, ["--machine", machine.id, "agent", "focus", paneID],
                     machine: machine)
        }
    }

    /// One run of a focus command; a failure reaches both log sinks.
    private func runFocus(_ executable: String, _ arguments: [String], machine: HerdrMachine) {
        let result = ProcessRunner.run(executable, arguments, timeout: cliTimeout)
        guard ProcessRunner.output(result, label: "herdr remote focus",
                                   arguments: arguments, throttle: focusThrottle) == nil else { return }
        Log.agent.error("herdr remote focus failed machine=\(machine.label, privacy: .public)")
    }

    /// The default runner: one bounded `herdr` run off the calling thread.
    static func spawn(_ executable: String, _ arguments: [String], _ timeout: TimeInterval,
                      _ completion: @escaping (ProcessResult) -> Void) {
        ProcessRunner.runDetached(executable, arguments, timeout: timeout, completion: completion)
    }

    // MARK: - Polling

    private func startPolling() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: pollInterval)
        timer.setEventHandler { [weak self] in
            self?.cycle()
        }
        timer.resume()
        self.timer = timer
    }

    private func cycle() {
        guard running, !cycleInFlight else { return }
        // Resolved per cycle: a herdr installed while ribbon runs is picked up
        // without a restart.
        guard let executable = locateBinary() else {
            logMissingBinary()
            return
        }
        loggedMissingBinary = false
        cycleInFlight = true
        let generation = self.generation
        runner(executable, ["machine", "list", "--json"], cliTimeout) { [weak self] result in
            let catalog = HerdrRemoteBridge.decodeCatalog(result)
            self?.receiveCatalog(catalog, executable: executable, generation: generation)
        }
    }

    private static func decodeCatalog(_ result: ProcessResult) -> [HerdrMachine]? {
        guard !result.timedOut, result.launchError == nil, result.status == 0 else { return nil }
        return HerdrMachine.catalog(from: result.stdout)
    }

    /// Runs on the runner's queue; the hop keeps the bridge state on `queue`.
    private func receiveCatalog(_ catalog: [HerdrMachine]?, executable: String, generation: Int) {
        queue.async { [weak self] in
            self?.handleCatalog(catalog, executable: executable, generation: generation)
        }
    }

    private func handleCatalog(_ catalog: [HerdrMachine]?, executable: String, generation: Int) {
        guard running, generation == self.generation else { return }
        if let catalog {
            loggedCatalogFailure = false
            machines = catalog
            // A machine that left the catalog, or was disabled, has nothing
            // left to describe: drop its agents instead of keeping them lit.
            let liveIDs = Set(catalog.map(\.id))
            agents = agents.filter { liveIDs.contains($0.key) }
            failures = failures.filter { liveIDs.contains($0.key) }
            failedMachines = failedMachines.intersection(liveIDs)
        } else {
            // A transient CLI failure keeps the machines we already knew.
            logCatalogFailure()
        }
        guard !machines.isEmpty else {
            cycleInFlight = false
            publish()
            return
        }
        pollMachines(machines, executable: executable, generation: generation)
    }

    /// Runs one `agent list` per machine, applies them together, then publishes
    /// once: a half-updated union would flicker the chip between machines.
    private func pollMachines(_ machines: [HerdrMachine], executable: String, generation: Int) {
        let group = DispatchGroup()
        var results: [String: Result<[HerdrAgentInfo], HerdrTransportError>] = [:]
        for machine in machines {
            let arguments = ["--machine", machine.id, "agent", "list"]
            group.enter()
            runner(executable, arguments, cliTimeout) { [weak self] result in
                // Decoding is pure, so it happens where the output lands; only
                // the resulting value crosses onto the bridge queue.
                let decoded = HerdrRemoteBridge.decodeAgentList(result)
                guard let self else {
                    group.leave()
                    return
                }
                self.queue.async {
                    results[machine.id] = decoded
                    group.leave()
                }
            }
        }
        group.notify(queue: queue) { [weak self] in
            self?.finishCycle(results, machines: machines, generation: generation)
        }
    }

    private static func decodeAgentList(_ result: ProcessResult)
        -> Result<[HerdrAgentInfo], HerdrTransportError> {
        if result.timedOut { return .failure(.transport("timeout")) }
        if let error = result.launchError { return .failure(.transport(error)) }
        guard result.status == 0 else { return .failure(.transport("exit \(result.status)")) }
        // The one-shot CLI owns the only request in flight, so its echoed id is
        // not worth checking.
        return HerdrAgentListResponse.decode(result.stdout, requestID: nil)
    }

    private func finishCycle(_ results: [String: Result<[HerdrAgentInfo], HerdrTransportError>],
                             machines: [HerdrMachine], generation: Int) {
        guard running, generation == self.generation else { return }
        cycleInFlight = false
        for machine in machines {
            switch results[machine.id] ?? .failure(.transport("no result")) {
            case .success(let infos):
                agents[machine.id] = infos.compactMap { herdrView(from: $0, machine: machine) }
                    .sorted { $0.paneID < $1.paneID }
                failures[machine.id] = 0
                failedMachines.remove(machine.id)
                contactDate = now()
            case .failure(let error):
                let count = (failures[machine.id] ?? 0) + 1
                failures[machine.id] = count
                // Two missed polls ride out a transient SSH failure; the third
                // means the machine is gone, and its stale agents would lie.
                if count >= 3 {
                    agents[machine.id] = nil
                }
                logMachineFailure(machine, error: error)
            }
        }
        publish()
    }

    // MARK: - Failure logging

    private func logMissingBinary() {
        guard !loggedMissingBinary else { return }
        loggedMissingBinary = true
        log("herdr remote poll failed: herdr not found; keeping the last snapshot")
        Log.agent.notice("herdr remote poll failed: herdr not found; keeping the last snapshot")
    }

    private func logCatalogFailure() {
        guard !loggedCatalogFailure else { return }
        loggedCatalogFailure = true
        log("herdr remote machine list failed; keeping the previous machines")
        Log.agent.error("herdr remote machine list failed; keeping the previous machines")
    }

    /// One error line per failure stretch per machine.
    private func logMachineFailure(_ machine: HerdrMachine, error: HerdrTransportError) {
        guard failedMachines.insert(machine.id).inserted else { return }
        switch error {
        case .api(let code, _):
            log("herdr remote poll failed machine=\(machine.label) code=\(code); keeping the last snapshot")
            Log.agent.error("herdr remote poll failed machine=\(machine.label, privacy: .public) code=\(code, privacy: .public)")
        case .transport(let reason):
            log("herdr remote poll failed machine=\(machine.label) (\(reason)); keeping the last snapshot")
            Log.agent.error("herdr remote poll failed machine=\(machine.label, privacy: .public)")
        }
    }

    // MARK: - Publishing

    private func publish() {
        let snapshot = HerdrSnapshot(agents: sortedAgents(), contactDate: contactDate)
        DispatchQueue.main.async { [weak self] in
            self?.onUpdate?(snapshot)
        }
    }

    /// The union of every machine, ordered by machine id, then pane id.
    private func sortedAgents() -> [HerdrAgentView] {
        agents.values.flatMap { $0 }.sorted {
            let left = $0.machine?.id ?? ""
            let right = $1.machine?.id ?? ""
            return left == right ? $0.paneID < $1.paneID : left < right
        }
    }
}
