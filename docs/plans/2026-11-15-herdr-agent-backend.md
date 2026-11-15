# Herdr Agent Backend - Development Plan

Date: 2026-11-15
Repo: ribbon (this repository)
Target: herdr 0.9.5 (protocol 22)
Status: P1 landed (poll + jump); P2 events subscription is future work

## 1. Goals

- Add herdr as a second source behind the existing 56 pt agent chip, without
  changing any opencode behavior.
- Show herdr `working` / `blocked` / `done` as the chip's busy / awaiting / done
  states, merged with the opencode state under the existing precedence:
  awaiting, then busy, then done, then idle.
- Drop a herdr agent whose opencode session the chip already tracks, so one
  session never counts twice.
- On a chip tap: opencode permission/form cards keep priority, then a blocked
  herdr card, then the existing opencode jump, then a herdr jump.
- Jump to a herdr pane by asking herdr to focus it first, then bringing the
  matching WezTerm pane (or WezTerm itself) to the front.
- Add a "Herdr Agents" menu switch, persisted in `agent.json` as
  `herdrEnabled`, defaulting to true for existing files.

## 2. Non-goals

- No herdr event subscription in P1. The protocol has no agent push channel this
  client uses yet; polling is the only source.
- No pane input. Ribbon never sends keys, text or approvals to a herdr pane.
  The only mutating request is `agent.focus`.
- No herdr session management. Ribbon never creates, renames, closes or
  configures herdr sessions, workspaces, tabs or panes.
- No new TCC permission, no Accessibility, no Apple Events, no sandboxing change.
- No per-agent chip. The bar always shows one aggregate chip.

## 3. Verified API facts

| Fact | Value |
|---|---|
| Socket path | `~/.config/herdr/herdr.sock` (default session socket) |
| Liveness signal | The socket file exists while herdr runs; it is unlinked on stop |
| Connection model | One request per connection; the server answers one line and closes |
| Request envelope | `{"id": "...", "method": "...", "params": {...}}` |
| Response envelope | `{"id": "...", "result": {...}}` or `{"id": "...", "error": {"code": "...", "message": "..."}}` |
| Poll request | `agent.list` with empty params; result type is `agent_list` |
| Poll result | `result.agents[]`; each entry carries `terminal_id`, `agent_status`, `workspace_id`, `tab_id`, `pane_id`, `focused`, `revision`, optional names, `cwd`, `foreground_cwd` and `agent_session` |
| Status vocabulary | `idle`, `working`, `blocked`, `done` (anything else decodes as `unknown` and is dropped) |
| Session handle | `agent_session = {source, agent, kind, value}`; `source == "herdr:opencode"` and `kind == "id"` is the opencode session id |
| Focus request | `agent.focus` with `params.target = pane_id` |
| Request timeout | 5 s read and write; a response line is capped at 1 MiB |
| Poll interval | 3 s, matching the opencode running-set backstop |

## 4. Architecture

```
~/.config/herdr/herdr.sock
        |
        |  HerdrServiceLocator (DispatchSource watch on file + nearest ancestor)
        v
   socket appears / disappears
        |
        |  HerdrSocketTransport (one blocking unix-socket connection per request)
        v
   HerdrAgentBridge (poll agent.list every 3 s, decode, sort by pane id)
        |
        |  main queue
        v
   HerdrMerge.delta(from:excludingOpencodeSessionIDs:)
        |
        |  AgentSnapshot.sessionIDs (every session the opencode store tracks)
        v
   AgentChipAggregate.chip(opencode:herdr:)
        |
        v
   AgentChipView (unchanged 56x24 paint) + AgentCardView (herdr kind)
        |
        v  tap
   HerdrAgentBridge.focus(workspaceID:paneID:) first, then WeztermLocator
        |
        v
   wezterm cli activate-tab / activate-pane; NSRunningApplication activates WezTerm
```

Principles:

- `HerdrMerge` and `AgentChipAggregate` are pure and injected with values only;
  no socket, clock or main thread is needed to test them.
- The controller glue is thin: it stores the latest snapshots, recomputes the
  delta when either side changes, and renders the merged state.
- The chip stays transition-driven. Identical republishes from either backend
  touch nothing and announce nothing.
- herdr is discover-only: Ribbon never starts or stops a herdr server.

## 5. Phases

### P1 - Poll and jump (this change)

Files:

- `Sources/Herdr/AgentChipAggregate.swift`
- `Sources/Herdr/HerdrAgentBridge.swift`, `HerdrMerge.swift`, `HerdrModels.swift`,
  `HerdrServiceLocator.swift`, `HerdrTransport.swift` (backend already present)
- `Sources/OpenCode/AgentBridge.swift` (`AgentSnapshot.sessionIDs`)
- `Sources/OpenCode/AgentCardMachine.swift` (`AgentCardTarget.Kind.herdr`)
- `Sources/AgentCardView.swift` (one "Jump" action cell, identity text)
- `Sources/TouchBarController.swift`, `TouchBarController+Agent.swift`,
  `TouchBarController+AgentCard.swift` (bridge lifecycle, merge, cards, jumps)
- `Sources/AgentConfig.swift`, `Sources/AppDelegate.swift` (menu switch)
- `Sources/WeztermLocator.swift` (`herdr` as a second agent binary)
- `Tests/AgentChipAggregateTests.swift`, plus extensions to the existing
  config, card, bridge and locator tests

Behavior:

- The chip is visible while either backend has something to show.
- Counts add across backends; awaiting outranks busy, busy outranks done.
- `herdr.hasDone` can stay true until herdr marks the agent seen. The 3 s done
  timer therefore triggers a recompute: a still-true herdr done state re-lights
  `done` without flicker, a false one clears it.
- A blocked herdr card shows the agent name and one `Jump` cell. It never
  submits, answers, interrupts or flashes a failure.
- A herdr jump calls `agent.focus` before the WezTerm lookup. If no pane
  matches, WezTerm is still activated, matching the existing opencode no-pane
  path.
- The "Herdr Agents" item sits under the agent chip item, is enabled only while
  the chip is enabled, and reflects its state with a checkmark.

Verification:

- `make lint`
- `make test`
- Manual: a herdr working/blocked/done agent changes the chip; a tap on a
  blocked agent opens the Jump card; Jump focuses the pane and raises WezTerm;
  toggling Herdr Agents starts and stops only the herdr side.

### P1.1 - Routing an opencode tap through herdr

The P1 jump had two holes, both verified live against herdr 0.9.5 (opencode
running inside a herdr pane, which is the common setup):

- Tap routing only knew two paths, and the opencode one never called the herdr
  bridge. A session the opencode backend tracks therefore raised WezTerm but
  never focused the herdr pane hosting it.
- The WezTerm lookup matched cwd, and a herdr agent's cwd is the agent pane
  inside herdr (~/.ssh, a repo), never the client pane's cwd (where herdr was
  launched). The lookup returned nil and only the app came forward.

Behavior:

- `HerdrChipDelta.hostedOpencodeAgents` keeps the agents the opencode dedupe
  drops. They stay out of the counts, the blocked card and the rotation; they
  exist only so a tap can find the pane behind a tracked session.
- An opencode jump (chip target or card identity) routes through the herdr jump
  when the session is in that list, and stays the plain WezTerm jump otherwise.
- The herdr jump sends `workspace.focus` with `workspace_id` first, then
  `agent.focus` with `target`. Verified: `workspace.focus` moves the mux
  without switching tabs, so the agent focus lands in a visible workspace.
- The terminal half locates the client pane by command line (executable's last
  path component == `herdr`), ignoring cwd, and raises it; no pane means the app
  is raised, as before.

### P2 - Events subscription (future)

- Subscribe to herdr's event stream, if a future protocol exposes agent state
  changes, and use the 3 s poll only as a reconnect backstop.
- Keep `HerdrMerge` and `AgentChipAggregate` unchanged: they consume values, not
  transports.

## 6. Test strategy

- Pure merge matrix: `AgentChipAggregateTests` covers nil-herdr passthrough, both
  empty, off-plus-herdr, count addition and every precedence pair.
- Dedupe: `HerdrMergeTests` already covers the exclusion set; the opencode side
  adds `AgentSnapshot.sessionIDs` with an assertion that every listed session
  surfaces.
- Card: `AgentCardMachineTests` opens a herdr target and proves it never enters
  a submit phase; `AgentCardCellsTests` pins the single "Jump" cell and the
  identity text.
- Config: a legacy file without `herdrEnabled` reads true, the two switches
  round-trip independently, and invalidation re-reads the file.
- Locator: herdr wins the cmdline and tty matching stages, and a herdr daemon or
  a grep row does not qualify.
- No UI tests: the repository has none, and the Touch Bar cannot be driven in a
  unit test.
