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
| `lifecycle/` | M1: one conversation's turn queue: prompts, model switch, suspend/revive, crash | as-built reproduces 3 bugs; fixed passes |

### lifecycle (M1)

Modelled from scooter `91f24a62`. Invariants:

- **Conservation:** every accepted prompt is in exactly one of queue,
  running batch, `pendingQueue` or done, and none is dropped. Identical
  prompts are distinct; nothing dedupes them.
- **ModelRespected:** each prompt runs on the model it asked for.
- **EventuallyRuns** (fixed only, under fairness): every accepted prompt
  completes, even across suspends and crashes.

| Config | Result | Shortest trace |
|---|---|---|
| `Bug1a_ModelSwitch` | Conservation violated | p3 queued on model B; p1 arrives for model A; `applyModelSwitch` stops the busy bridge and `stop()` discards the drained queue (`manager.ts:1131`, `bridge.ts:2301`). 4 states. |
| `BugCrashLosesQueue` | Conservation violated | p1 queued; agent-host crashes; the queue lived only in memory. 4 states. |
| `BugReviveWrongModel` | ModelRespected violated | p1 (model A) queued; suspend saves it to `pendingQueue` without its model; p3 (model B) revives the bridge on B, and p1 runs on B. 8 states. |
| `Fixed` | passes | Queue items carry their model; the bridge relaunches only when idle and keeps the queue; the queue is durable. |

## Fixed semantics (decided)

- A model switch waits for the running turn and keeps the queue.
- Repeated identical messages are kept.
- The queue is durable: a crash loses no accepted prompt.

`anchors.toml` maps model actions to the scooter functions they stand for.
