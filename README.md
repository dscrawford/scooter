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
