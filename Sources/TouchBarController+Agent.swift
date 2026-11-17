import Cocoa

extension TouchBarController {
    // MARK: - Bridge lifecycle

    /// Starts both watches. Safe to call on every present: each bridge is
    /// created once and keeps running.
    func startAgentBridge() {
        // The menu switch is authoritative: a disabled chip must never create a
        // bridge, not even when the bar is presented.
        guard AgentConfig.isEnabled else { return }
        if agentBridge == nil {
            let bridge = AgentBridge(onUpdate: { [weak self] snapshot in
                // The bridge publishes on its own queue; every view change is a
                // main thread change.
                DispatchQueue.main.async {
                    self?.applyAgentUpdate(snapshot: snapshot)
                }
            })
            agentBridge = bridge
            bridge.start()
        }
        startHerdrBridgeIfNeeded()
    }

    /// Starts the herdr watch when both switches allow it.
    ///
    /// The bridge's callbacks are checked against the live field, so a snapshot
    /// from a bridge that was already replaced cannot repaint the chip.
    private func startHerdrBridgeIfNeeded() {
        guard AgentConfig.isEnabled, AgentConfig.isHerdrEnabled else { return }
        if herdrBridge == nil {
            let bridge = HerdrAgentBridge(socketPath: HerdrServiceLocator.defaultSocketPath)
            herdrBridge = bridge
            bridge.onUpdate = { [weak self, weak bridge] snapshot in
                DispatchQueue.main.async {
                    guard let self, let bridge, self.herdrBridge === bridge else { return }
                    self.applyHerdrUpdate(snapshot)
                }
            }
            bridge.onUnhealthy = { [weak self, weak bridge] in
                DispatchQueue.main.async {
                    guard let self, let bridge, self.herdrBridge === bridge else { return }
                    self.applyHerdrUnhealthy()
                }
            }
            bridge.start()
        }
        startHerdrRemoteBridgeIfNeeded()
    }

    /// Starts the SSH-machine half, independent of the local socket.
    ///
    /// The same identity guard as the local bridge keeps a snapshot from a
    /// replaced bridge out of the chip.
    private func startHerdrRemoteBridgeIfNeeded() {
        guard AgentConfig.isEnabled, AgentConfig.isHerdrEnabled else { return }
        guard herdrRemoteBridge == nil else { return }
        let remote = HerdrRemoteBridge()
        herdrRemoteBridge = remote
        remote.onUpdate = { [weak self, weak remote] snapshot in
            DispatchQueue.main.async {
                guard let self, let remote, self.herdrRemoteBridge === remote else { return }
                self.applyHerdrRemoteUpdate(snapshot)
            }
        }
        remote.start()
    }

    /// Stops the herdr watch and drops its contribution.
    private func stopHerdrBridge() {
        herdrBridge?.stop()
        herdrBridge = nil
        herdrSnapshot = nil
        herdrRemoteBridge?.stop()
        herdrRemoteBridge = nil
        herdrRemoteSnapshot = nil
        herdrDelta = nil
    }

    /// Stops both watches and the chip's timers.
    func stopAgentBridge() {
        agentBridge?.stop()
        agentBridge = nil
        stopHerdrBridge()
        agentAnimationTimer?.invalidate()
        agentAnimationTimer = nil
        agentAnimationStart = nil
        agentDoneTimer?.invalidate()
        agentDoneTimer = nil
        resetAgentCard()
        renderMergedAgentChip()
    }

    /// Asks the bridges to recompute and repaints the merged state.
    ///
    /// Called at the end of the workspace refresh and when the done window
    /// expires, so time-based state changes do not need an event. The repaint is
    /// what lets an expired opencode done window coexist with a still-true
    /// herdr done state: the merged state re-lights `done` without flicker, and
    /// a false herdr state clears it.
    func updateAgentChip() {
        agentBridge?.refresh()
        renderMergedAgentChip()
    }

    // MARK: - Rendering

    /// Applies one published opencode snapshot. Main thread only.
    func applyAgentUpdate(snapshot: AgentSnapshot) {
        guard !didShutdown else { return }
        agentSnapshot = snapshot
        // The session set feeds the herdr dedupe; a new opencode snapshot can
        // change which herdr entries still count.
        recomputeHerdrDelta()
        // Permissions waiting -> the 0.5s skip; nothing to approve -> the
        // longer 1.2s interrupt hold. Decided per snapshot, applied on the next
        // press.
        agentChip.longPressThreshold = snapshot.triage.isEmpty
            ? Theme.Timing.agentInterruptHold
            : Theme.Timing.agentLongPressThreshold
        // The card is checked on every snapshot, even when the chip pair is
        // unchanged: the queue can change without the chip state changing.
        syncAgentCard(with: snapshot, visible: mergedAgentVisible())
        renderMergedAgentChip()
    }

    /// Applies one published herdr snapshot. Main thread only.
    func applyHerdrUpdate(_ snapshot: HerdrSnapshot) {
        guard !didShutdown else { return }
        herdrSnapshot = snapshot
        recomputeHerdrDelta()
        // A herdr card closes when its agent stops being blocked, even if the
        // opencode queues are unchanged.
        syncAgentCard(with: agentSnapshot, visible: mergedAgentVisible())
        renderMergedAgentChip()
    }

    /// Applies one published SSH-machine snapshot. Main thread only.
    func applyHerdrRemoteUpdate(_ snapshot: HerdrSnapshot) {
        guard !didShutdown else { return }
        herdrRemoteSnapshot = snapshot
        recomputeHerdrDelta()
        syncAgentCard(with: agentSnapshot, visible: mergedAgentVisible())
        renderMergedAgentChip()
    }

    /// Drops the local socket's contribution after a failed poll or a vanished
    /// socket. The SSH machines keep theirs: the delta is rebuilt from the
    /// sources that remain.
    func applyHerdrUnhealthy() {
        guard !didShutdown else { return }
        herdrSnapshot = nil
        recomputeHerdrDelta()
        syncAgentCard(with: agentSnapshot, visible: mergedAgentVisible())
        renderMergedAgentChip()
    }

    /// Rebuilds the herdr delta against the latest opencode session set.
    private func recomputeHerdrDelta() {
        let snapshots = [herdrSnapshot, herdrRemoteSnapshot].compactMap { $0 }
        guard !snapshots.isEmpty else {
            herdrDelta = nil
            return
        }
        herdrDelta = HerdrMerge.delta(from: snapshots,
                                      excludingOpencodeSessionIDs: agentSnapshot?.sessionIDs ?? [])
    }

    /// The chip is visible while either backend has something to show.
    ///
    /// The menu switch is ANDed here, not in either bridge: a disabled chip is
    /// collapsed even if a snapshot arrives from a bridge that is shutting down.
    private func mergedAgentVisible() -> Bool {
        guard AgentConfig.isEnabled else { return false }
        let opencodeVisible = AgentBridgeHealth.visible(enabled: true,
                                                        bridgeVisible: agentSnapshot?.visible ?? false)
        let herdrVisible = !(herdrDelta?.jumpTargets.isEmpty ?? true)
        return opencodeVisible || herdrVisible
    }

    /// Derives the chip visual from the merged state. Main thread only.
    ///
    /// The guard keeps this transition-driven: identical republishes from either
    /// bridge touch nothing and announce nothing.
    private func renderMergedAgentChip() {
        guard !didShutdown else { return }
        let chip = AgentChipAggregate.chip(opencode: agentSnapshot?.chip ?? .off,
                                           herdr: herdrDelta)
        let visible = mergedAgentVisible()
        guard chip != agentState || visible != agentVisible else { return }
        agentState = chip
        agentVisible = visible

        // The announcement belongs to this discrete transition: the guard above
        // is the only way in, and no tick or poll path reaches it unchanged.
        if case .awaiting(let count) = chip {
            // Same wording as the chip's AX value, singular included.
            let text = count == 1 ? "1 approval waiting" : "\(count) approvals waiting"
            announce(text, element: agentChip)
        }

        let visual = AgentChipVisual.visual(for: chip)
        setAgentChipVisible(visible)
        agentChip.apply(visual)
        // A collapsed chip has nothing to animate, whatever the state says.
        updateAgentAnimation(visible ? visual : AgentChipVisual.visual(for: .off))
        scheduleDoneExpiry(for: chip)
        log("agent chip state=\(Self.agentStateName(chip)) visible=\(visible ? 1 : 0)")
    }

    /// Applies the menu switch live: no restart, no re-present.
    ///
    /// Disabling stops both bridges and explicitly collapses the chip, so a
    /// stale snapshot cannot bring it back; enabling starts discovery from
    /// scratch.
    func applyAgentEnabled(_ enabled: Bool) {
        guard !didShutdown else { return }
        if enabled {
            startAgentBridge()
        } else {
            // Drop the snapshot before recomputing so the collapse is a step to
            // off, never an announcement of the state being hidden.
            agentSnapshot = nil
            stopAgentBridge()
            agentState = nil
            agentVisible = false
            setAgentChipVisible(false)
            agentChip.apply(AgentChipVisual.visual(for: .off))
        }
    }

    /// Applies the herdr switch live, leaving the opencode bridge untouched.
    func applyHerdrEnabled(_ enabled: Bool) {
        guard !didShutdown else { return }
        if enabled {
            startHerdrBridgeIfNeeded()
        } else {
            stopHerdrBridge()
        }
        syncAgentCard(with: agentSnapshot, visible: mergedAgentVisible())
        renderMergedAgentChip()
    }

    /// Collapses the chip by width, never by removing it: the level pill is
    /// anchored to its leading edge.
    private func setAgentChipVisible(_ visible: Bool) {
        let collapsed = !visible
        if agentChip.isHidden != collapsed {
            agentChip.isHidden = collapsed
        }
        let width = visible ? Theme.Layout.chipWidth : 0
        guard let constraint = agentChipWidth, constraint.constant != width else { return }
        constraint.constant = width
        container.needsLayout = true
    }

    /// Starts, keeps or stops the single animation timer.
    private func updateAgentAnimation(_ visual: AgentChipVisual) {
        // Reduce Motion: the pill keeps its fill, border and number, but the
        // breath and the sweep never run, so no timer is armed at all.
        let animates = (visual.pulses || visual.hairline)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard animates else {
            agentAnimationTimer?.invalidate()
            agentAnimationTimer = nil
            agentAnimationStart = nil
            agentChip.animate(elapsed: 0)
            return
        }
        // Continue an existing phase; a state change between two animated states
        // must not make the pulse jump.
        agentChip.animate(elapsed: agentAnimationStart.map { Date().timeIntervalSince($0) } ?? 0)
        guard agentAnimationTimer == nil else { return }
        agentAnimationStart = Date()
        // 10 Hz is the plan's ceiling: enough for a 1.2 s breath and a 2.4 s
        // sweep, and cheap because only layer properties change.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tickAgentAnimation()
        }
        RunLoop.main.add(timer, forMode: .common)
        agentAnimationTimer = timer
    }

    private func tickAgentAnimation() {
        guard let start = agentAnimationStart else { return }
        agentChip.animate(elapsed: Date().timeIntervalSince(start))
    }

    /// `done` is the only state that ends on the clock alone, so it gets one
    /// one-shot republish at the store's own deadline.
    private func scheduleDoneExpiry(for state: AgentChipState) {
        agentDoneTimer?.invalidate()
        agentDoneTimer = nil
        guard case .done = state else { return }
        let timer = Timer(timeInterval: AgentSessionStore.doneDuration, repeats: false) { [weak self] _ in
            self?.agentDoneTimer = nil
            self?.updateAgentChip()
        }
        RunLoop.main.add(timer, forMode: .common)
        agentDoneTimer = timer
    }

    private static func agentStateName(_ state: AgentChipState) -> String {
        switch state {
        case .off: return "off"
        case .idle: return "idle"
        case .busy(let count): return "busy(\(count))"
        case .awaiting(let count): return "awaiting(\(count))"
        case .done: return "done"
        }
    }

    // MARK: - Announcements

    /// Posts one VoiceOver announcement.
    ///
    /// Only ever called from a discrete transition - a chip state change, a card
    /// opening, an accepted reply, a failed reply. Never call it from the 10 Hz
    /// animation tick or a poll, which would repeat the same sentence at the
    /// timer's frequency.
    func announce(_ message: String, element: NSView) {
        NSAccessibility.post(element: element,
                             notification: .announcementRequested,
                             userInfo: [
                                .announcement: message,
                                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                             ])
    }
}
