# scooter-verify

TLA+ models of the concurrent, stateful parts of
[Scooter](https://github.com/chadac-me/scooter): conversation lifecycle and
turn queue, placement and fencing, shared sandboxes, delivery protocols and
the warm store. Each model keeps Scooter's state and decisions and drops
HTTP, k8s, SQL and the LLM. Each action is one step between two `await`s in
the real code, so TLC explores every interleaving of a small instance.

Every model has two variants:

- **asbuilt** follows scooter as it is. Its bug configs must fail, each
  with one named invariant: that's the reproduction.
- **fixed** is the behaviour a fix must meet. It must pass every invariant
  and its liveness properties.

`expect.txt` in each model directory lists each config and the outcome TLC
must report. CI fails if a bug stops reproducing (the model or the code
changed) or the fixed variant breaks.

## Run

```sh
nix run .#check            # every model, against expect.txt
nix develop -c tlc -config lifecycle/Bug1a_ModelSwitch.cfg lifecycle/TurnQueue.tla
```

## Models

| Dir | Model | Status |
|---|---|---|
| `lifecycle/` | M1: one conversation's turn queue: prompts, model switch, suspend/revive, crash | as-built reproduces 5 bugs; fixed passes |
| `placement/` | M2: placement row, Sandbox, one pod, router and controller | as-built reproduces 4 races; fixed passes |
| `handover/` | M2: two pods, readiness and crashes, the append fence, two controllers | as-built reproduces 2 races; fixed passes |
| `sandbox-share/` | M3: one sandbox shared by a root and a subagent | as-built reproduces 5 races; fixed passes |
| `delivery/` | M4: notification bus, Slack webhooks, scheduler system runs | as-built reproduces 7 races; fixed passes |
| `appendfail/` | M5: a failed durable append mid-run, its recovery, prompts meanwhile, a hand-off (scooter #1581, PR #1650) | as-built reproduces #1581 and 3 races in the first fix; fixed passes |

### lifecycle (M1)

Modelled from scooter `91f24a62`: prompts arriving through
`queueByThread`, model switches, the turn queue and pump, a multi-step
`suspend()` (drain, save, stop, clear), revive with `pendingQueue` replay,
and a pod crash.

`Fixes` picks which fixes are on. `Fixed.cfg` turns them all on. Each bug
config turns off exactly one, so it reproduces that bug alone.

| Fix | What it changes |
|---|---|
| `defer_switch` | A model switch waits for the running turn and keeps the queue. |
| `durable_queue` | The queue survives a crash; in-flight work is re-asked once. |
| `per_item_model` | Each item keeps its model; the bridge relaunches only when idle. |
| `serial_suspend` | A prompt that arrives while suspend is stopping the bridge goes to `pendingQueue`. |
| `dedupe_by_id` | Replay skips items by message id, not by text. |

Invariants:

- **NoLoss:** every accepted prompt has run or is still queued, running or
  saved.
- **NoDoubleRun:** no prompt completes twice.
- **ModelRespected:** each prompt runs on the model it asked for.
- **EventuallyRuns** (fixed only, under fairness): every accepted prompt
  completes, across suspends and crashes.

| Config | Result | Shortest trace |
|---|---|---|
| `Bug1a_ModelSwitch` | NoLoss, 4 states | p queued on model B; a prompt for model A stops the busy bridge, whose `stop()` discards the drained queue (`manager.ts:1131`, `bridge.ts:2301`). |
| `Bug3d_CrashLosesQueue` | NoLoss, 4 states | p queued; the pod crashes; the queue lived only in memory. |
| `BugReviveWrongModel` | ModelRespected, 7 states | Prompts for A and B are queued together and pump coalesces them into one run on one model. `pendingQueue` also drops the model, so replayed items run on whatever model revives. |
| `Bug1d_PromptDuringSuspend` | NoLoss, 9 states | suspend drains and calls `bridge.stop()`; during its await `bridgeFor` still returns the closed bridge, so a new prompt is queued there and vanishes when `entry.bridge` is cleared (`manager.ts:1932-1950`). |
| `Bug3a_RepeatedText` | NoLoss, 11 states | "yes" runs; a second "yes" is saved during suspend; replay skips it because that text already ran (`manager.ts:1197`). |
| `Fixed` | passes, ~228k states, ~1 min | |

## Fixed semantics (decided)

- A model switch waits for the running turn and keeps the queue.
- Repeated identical messages are kept.
- The queue is durable: a crash loses no accepted prompt.

`anchors.toml` maps model actions to the scooter functions they stand for.

TLC sizes its heap from the host; `scripts/check.sh` caps it with
`JAVA_TOOL_OPTIONS` (default `-Xmx1500m`).

### placement (M2)

Modelled from scooter `91f24a62`: the `conversations` row (phase,
`host_pod`, generation), the Sandbox's `operatingMode`, one agent-host pod
(turns, idle suspend, local revive through `bridgeFor`, fire-and-forget
`setPhase`), the router's Lookup and claim CAS, and one controller leader
running `reconcile_once` (drift repair, detach, zombie repair, assign). The
controller reads the Sandboxes, then the rows, then writes; each is a step.

Every bug ends the same way: the row says Suspended and unhosted while the
sandbox runs a turn, so zombie repair suspends the sandbox mid-turn.

| Config | Fix turned off | Race |
|---|---|---|
| `BugR1_StaleMarkSuspended` | `fence_ctrl_phase` | Drift repair decides on generation G, a revive claims G+1, then the unguarded `set_phase('Suspended')` lands (R1). |
| `BugR2_LateHostPhase` | `fence_host_phase` | A suspend's `setPhase('Suspended')` lands after the next revive's `Assigned` (R2). |
| `BugWakeUnclaimed` | `claim_on_wake` | `bridgeFor` revives on the pod without claiming the row; the controller detaches before the late `Assigned` lands. |
| `BugDriftBeforeResume` | `sandbox_gen` | With fenced writes, drift repair still marks a fresh claim Suspended in the gap between the claim and the sandbox resuming. |

| Fix | What it changes |
|---|---|
| `fence_ctrl_phase` | The controller's phase writes are conditional on the generation it read; mark and release are one statement. |
| `fence_host_phase` | agent-host's `setPhase` is conditional on the generation the pod holds. |
| `claim_on_wake` | A local revive claims the row (CAS, generation + 1) before resuming the sandbox. |
| `sandbox_gen` | The Sandbox records the generation that last set its mode. Drift repair needs it to match the row, and zombie repair's patch is conditional on the Sandbox being as read. |

Invariant: **NoKillMidTurn**, the controller never suspends a sandbox while
a turn runs in it.

Not modelled yet: pod death, two pods, two controller leaders (R3) and the
time-based guards. As built, drift repair on a ready host waits 300 s
(`_DRIFT_REVIVE_GRACE_S`) and zombie repair 2 ticks (10 s); the model treats
any delay as possible, so R1 needs a revive slower than 300 s or an unready
host, while R2 and the local revive need only a `setPhase` delayed past
about 10 s.

### handover (M2, two pods)

Modelled from scooter `91f24a62`: two agent-host pods that can go NotReady
(SIGTERM drain, slow probe) or crash, the controller reassigning a
conversation whose host is not ready (`reconcile.py`), each pod's ownership
tracker (`pgOwnershipGuard.ts`, `onLost` stops the run), and the append
fence (`eventStore.ts`: host_pod = self and the tracker's generation; a
stale seq re-seeds and retries once). Controllers run as `Ctrls`
replicas acting at once, the worst case of a Lease handover (R3).

| Config | Fixes off | Fails | Trace |
|---|---|---|---|
| `BugHandoverOverlap` | `stop_before_handover` | `OneTurn` | Pod A goes NotReady mid-turn; the controller assigns B; a prompt starts a turn on B before A's `onLost` lands, so two turns share the sandbox. |
| `BugStaleRunAfterRegain` | both | `NoInterleave` | A stale controller snapshot moves A→B→A. A's tracker reads the row once, sees itself, and never fires `onLost`. A's old run then appends after B's run: the seq retry re-seeds and the fence passes at the new generation. |

Fixes:

- `run_gen_fence`: a run reads its generation from the row when it starts
  and presents that on every append, instead of the tracker's current one.
  `LogFixed` shows the log stays per-run even while runs overlap.
- `stop_before_handover`: the gaining pod starts no turn while another pod
  still runs one. This is the requirement, not a mechanism: the model reads
  the other pod's state directly. Scooter's hand-off grace only covers
  resuming a dangling run, and is time-based.

With the CAS on `set_assignment` and these fences, a second controller adds
no new failure here: every controller write is conditional on the row.

### sandbox-share (M3)

Modelled from scooter `91f24a62`: a root conversation R and its subagent C
on one pod sharing one Sandbox. It covers runs and their healing first exec,
`restartSandbox`, `stopSandbox` and its deferred suspend, `sweepIdle`
and `suspend`, child suspend and revive, `send_to_subagent` and the
subagent completion reaper (`index.ts` `reportCompletion`), and an
agent-host restart. Prompts to R while R itself is suspending are left to
the lifecycle model.

| Config | Fix off | Fails | Trace |
|---|---|---|---|
| `Bug2b_RestartMidRun` | `sandbox_gate` | `NoKill` | `restartSandbox` checks no other run is busy, then awaits `readCr`/`livePending`/`sizePending`; C starts a run meanwhile and the forced cycle cuts it off. |
| `BugStopMidRun` | `sandbox_gate` | `NoKill` | The same gap in `stopSandbox` (it awaits `pendingRestart` before `provisioner.suspend`). |
| `BugSweepRevivedChild` | `sandbox_gate` | `NoKill` | The sweep sees C suspended and R idle, then awaits; a prompt revives C, which starts a run. The final re-check skips descendants, so `suspend(R)` stops the pod under C's run. |
| `Bug4a_SendLost` | `finishing_gate` | `NoLostWork` | A prompt for C (a `send_to_subagent` acked "sent", or any other) is still in `prompt()`'s awaits, which `subagentIsBusy` can't see; the reaper publishes and `end(C)` drops it. |
| `Bug4c_DuplicateNotice` | `notice_dedupe` | `OneNotice` | agent-host restarts between the publish and `end(C)`; `notified` is in memory, so the backstop publishes again. |

Fixes:

- `sandbox_gate`: a restart, stop or suspend holds the sandbox from its
  check to its cycle. Other runs don't start meanwhile, and a subagent's
  revive waits for its root's suspend to finish, then revives the root. The
  sweep's final re-check includes descendants.
- `finishing_gate`: accepted prompts count as busy from the moment they're
  accepted, and once the reaper decides C is done, C takes no new prompts
  (`send_to_subagent` answers not-running).
- `notice_dedupe`: `subagent.finished` is published with a `dedupeKey`, like
  `job.exited` already is.

`OneNotice` checks at most one notice; that a notice is eventually sent is a
liveness property, not checked here.

### delivery (M4)

Three small specs, modelled from scooter `91f24a62`. Their configs are
prefixed with the spec they check.

**`Bus.tla`**: one conversation's notification inbox (`notify/bus.ts`,
`pgStore.ts` `takeUndelivered`), a `wait_for_notification` waiter, delivery
as a turn, a failing prompt, an interrupted turn and an agent-host restart.

| Config | Fix off | Fails | Trace |
|---|---|---|---|
| `Bus_Bug7a_DeliveredBeforeTurn` | `ack_after_turn` | `NoLoss` | `takeUndelivered` sets `delivered_at`, then `deliverTurn` prompts fire-and-forget; a failed prompt or a restart before it loses the notification. The same flaw covers 7b, a restart between the take and the topic un-deliver. |
| `Bus_Bug7c_InterruptedWait` | `requeue_on_interrupt` | `NoLoss` | The wait resolves with a notification, then the turn is interrupted before the model reads the result. |
| `Bus_BugRedeliverTwice` | `dedupe_turn` | `NoDuplicate` | With the ack after the turn, a restart between the two delivers it again. |

**`Slack.tla`**: mentions in one new Slack thread across two webhooks
replicas, with Slack retries (`contrib/slack/.../webhooks_handler.py`,
`scooter_webhooks_lib/store.py`).

| Config | Fix off | Fails | Trace |
|---|---|---|---|
| `Slack_BugH1_DedupePerReplica` | `shared_dedupe` | `OnePrompt` | `_SEEN_EVENT_IDS` is per process; a retry that lands on the other replica is forwarded again. |
| `Slack_BugH2_ConcurrentFirstMention` | `upsert_pending` | `NoLoss` | Two first mentions both find no map row; the second INSERT raises IntegrityError, and its retry is deduped. |
| `Slack_BugH3_PendingVsFlush` | `pending_recheck` | `NoLoss` | A mention reads PENDING, then stores its message after the creator's flush has read (H3: then deleted by key) or finished; it's never sent. |

**`SystemRuns.tla`**: `start_system_run` fired by several replicas.

| Config | Fix off | Fails | Trace |
|---|---|---|---|
| `SystemRuns_BugS2_EmptyForUpdate` | `lock_task_row` | `OneLiveRun` | `SELECT ... FOR UPDATE` on no running rows locks nothing, so two fires both insert `running`. |

Fixes:

- `ack_after_turn`: a take is a lease; `delivered_at` is set once the turn
  holding the notification is durable, and an expired lease returns it.
- `dedupe_turn`: enqueueing a notification's turn is idempotent on its id.
- `requeue_on_interrupt`: a wait result the model never read goes back to
  the inbox.
- `shared_dedupe`: event ids are deduped in a shared table.
- `upsert_pending`: the PENDING row is one `INSERT ... ON CONFLICT`; the
  loser queues its message.
- `pending_recheck`: storing a pending message is conditional on the map
  still being PENDING in the same statement; otherwise it's forwarded. This
  also removes H3's delete-by-key window, since the map points at the
  conversation before the flush starts.
- `lock_task_row`: `start_system_run` locks the task row first (or a partial
  unique index on running runs).

Not modelled: 7d-style admit failures (dropped by design), H4's pending
timeout, Slack's twin `app_mention`/`message` events (the same per-process
guard as H1), and S1/S3.

### appendfail (M5)

Modelled from scooter PR #1650 on `c1f3551f`: one conversation on pod A.
A run makes four durable appends (RUN_STARTED, the user message, output,
RUN_FINISHED), any of which can collide (bounded by `MaxFail`) or be
fenced once the conversation moves to pod B. A failure runs
`killUnwritable` → `stopLocalRun` → `recoverStoppedRun`, one await per
step: detach and drain, `cancel()`/`stop()`, `hostedElsewhere`,
`runMarkers`, the interrupted RUN_FINISHED, and the once-only re-queue
through `bridgeFor`. Prompts arrive meanwhile through `api.prompt`
(`bridgeFor`, then `acceptPrompt` saves to `pendingQueue`, then the
bridge it got), and a revive replays `pendingQueue` minus logged items.
B takes over only once A runs no turn (the handover model's
`stop_before_handover`); it closes buried open runs as interrupted,
resumes the latest and replays `pendingQueue`.

| Config | Fix off | Fails | Trace |
|---|---|---|---|
| `Bug1581_DropOnFail` | `requeue` | `NoStrand` | As on main: the user message append fails, the run is stopped, nothing re-queues it, and RUN_STARTED stays open: Assigned, `run_started_at` set, nothing running (#1581). |
| `BugResendReplayed` | `resend_logged_only` | `NoDoubleRun` | The in-flight prompt was saved and not yet logged. The re-queue's revive replays it from `pendingQueue`, then the re-queue sends it again. A variant decides "already logged" at re-queue time: a revive by another prompt during `cancel()` logs and runs it first. |
| `BugCloseLiveRun` | `close_own_run` | `LiveRunOpen` | During `cancel()` a new prompt revives the conversation and starts run r2. The recovery closes `danglingRunInfo`'s latest open run, which is r2, live. |
| `BugSkipSavedPrompt` | `replay_pending` | `NoStrand` | A prompt got the old bridge from `bridgeFor` and is saved after the failure detached it. Nothing was held, so the recovery returns; the prompt waits in `pendingQueue` until another message. |

Fixes:

- `requeue`: drain the stopped bridge's prompts, close the run, re-queue
  once (`appendRequeued`), and leave it all to the new owner if the
  conversation moved.
- `resend_logged_only`: at drain time, split the held prompts. Saved ones
  are left to revive's replay; only those the log already has (which the
  replay's dedupe skips) are re-sent.
- `close_own_run`: close the run that failed, by its run id, wherever it
  sits in the log, never the latest open run.
- `replay_pending`: with nothing held, still revive when `pendingQueue`
  has items.

Invariants: **NoDoubleRun**, **LiveRunOpen** (a run A executes stays open
in the log), **NoLoss** (every accepted prompt has run, waits somewhere, is
in an open run, or was visibly closed as interrupted), **NoStrand** and
**NoIdleWait** (with nothing in motion, no open run or saved prompt waits
behind a missing or idle bridge). Both exempt the case where the
once-only guard has already been used: those prompts wait in `pendingQueue`
for the next message, by design.

Out of scope: a prompt saved into a bridge detached by a stop that had
already finished (`stale`) is lifecycle's Bug1d. A failure during a running
stop restarts it with the union of both runs, standing in for the second
`stopLocalRun`.
