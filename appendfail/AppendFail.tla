---------------------------- MODULE AppendFail ----------------------------
(* One conversation on pod A when a durable append fails mid-run         *)
(* (scooter #1581, PR #1650): killUnwritable -> stopLocalRun, the        *)
(* recovery that closes the open run and re-queues its prompts, prompts  *)
(* arriving meanwhile, and a hand-off to another pod B.                  *)
EXTENDS Naturals, FiniteSets

CONSTANTS Fixes, Prompts, MaxFail, None

AllFixes == {"requeue", "resend_logged_only", "close_own_run", "replay_pending"}
ASSUME Fixes \subseteq AllFixes
ASSUME None \notin Prompts

Fixed(f) == f \in Fixes

VARIABLES
  owner,       \* host_pod: "A" or "B"; A's appends are fenced once it is B
  pending,     \* entry.pendingQueue (durable): accepted, not yet logged
  logged,      \* prompts whose user message is in the event log
  done,        \* [Prompts -> Nat]: turns that ran the prompt to the end
  interrupted, \* prompts whose run the log closed as interrupted, unfinished
  open,        \* runs the log has open: [id, p]; the latest sets run_started_at
  nextRun,
  bridge,      \* id of entry.bridge on A, 0 if none
  nextBridge,
  queue,       \* [Prompts -> Nat]: copies queued on the current bridge
  run,         \* A's executing run: [id, p, stage], or None
  fails,       \* collisions used (appends that fail while A still owns)
  stop,        \* stopLocalRun / recoverStoppedRun: [pc, held, resend, failed, read]
  guard,       \* appendRequeued has this conversation
  arr,         \* [Prompts -> "new" | "bridge" | "accept" | "done" | "refused"]
  arrRef,      \* the bridge bridgeFor handed each arrival
  stale,       \* accepted into a bridge detached by a stop that has finished:
               \* lifecycle Bug1d (serial_suspend), not this model's
  handedOff, adopted

vars == <<owner, pending, logged, done, interrupted, open, nextRun, bridge,
          nextBridge, queue, run, fails, stop, guard, arr, arrRef, stale, handedOff, adopted>>

\* Appends a run makes, in order: RUN_STARTED, the user message, the
\* agent's output, RUN_FINISHED.
Stages == {"start", "msg", "work", "finish"}
Pcs == {"idle", "cancel", "check", "read", "close", "requeue"}
NoStop == [pc |-> "idle", held |-> {}, resend |-> {}, failed |-> {}, read |-> {}]
Accepted == {x \in Prompts : arr[x] = "done"} \cup pending \cup logged

TypeOK ==
  /\ owner \in {"A", "B"}
  /\ pending \subseteq Prompts /\ logged \subseteq Prompts
  /\ done \in [Prompts -> 0..3] /\ queue \in [Prompts -> 0..3]
  /\ run = None \/ (run.p \in Prompts /\ run.stage \in Stages)
  /\ stop.pc \in Pcs /\ stop.held \subseteq Prompts /\ stop.failed \subseteq Nat
  /\ arr \in [Prompts -> {"new", "bridge", "accept", "done", "refused"}]

Init ==
  /\ owner = "A" /\ pending = {} /\ logged = {}
  /\ done = [x \in Prompts |-> 0] /\ interrupted = {}
  /\ open = {} /\ nextRun = 1
  /\ bridge = 1 /\ nextBridge = 2 /\ queue = [x \in Prompts |-> 0]
  /\ run = None /\ fails = 0 /\ stop = NoStop /\ guard = FALSE
  /\ arr = [x \in Prompts |-> "new"] /\ arrRef = [x \in Prompts |-> 0]
  /\ stale = {}
  /\ handedOff = FALSE /\ adopted = FALSE

\* danglingRunInfo: the latest open run, 0 if none.
Latest == IF open = {} THEN 0 ELSE CHOOSE i \in {o.id : o \in open} : \A o \in open : o.id <= i

Enq(q, S) == [x \in Prompts |-> q[x] + (IF x \in S THEN 1 ELSE 0)]

\* revive(): a fresh bridge; requeuePending replays pending items not logged.
ReviveQueue == Enq([x \in Prompts |-> 0], pending \ logged)

------------------------------------------------------------------------------
(* A prompt arrives (api.prompt): bridgeFor, then acceptPrompt + prompt.   *)

ArriveStart(x) ==
  /\ arr[x] = "new" /\ owner = "A"
  /\ arr' = [arr EXCEPT ![x] = "bridge"]
  /\ UNCHANGED <<owner, pending, logged, done, interrupted, open, nextRun, bridge,
                 nextBridge, queue, run, fails, stop, guard, arrRef, stale, handedOff, adopted>>

\* bridgeFor: the live bridge, else refuse (hosted elsewhere) or revive.
ArriveBridge(x) ==
  /\ arr[x] = "bridge"
  /\ \/ /\ bridge # 0
        /\ arrRef' = [arrRef EXCEPT ![x] = bridge]
        /\ arr' = [arr EXCEPT ![x] = "accept"]
        /\ UNCHANGED <<bridge, nextBridge, queue>>
     \/ /\ bridge = 0 /\ owner = "B"
        /\ arr' = [arr EXCEPT ![x] = "refused"]
        /\ UNCHANGED <<bridge, nextBridge, queue, arrRef>>
     \/ /\ bridge = 0 /\ owner = "A"
        /\ bridge' = nextBridge /\ nextBridge' = nextBridge + 1
        /\ queue' = ReviveQueue
        /\ arrRef' = [arrRef EXCEPT ![x] = nextBridge]
        /\ arr' = [arr EXCEPT ![x] = "accept"]
  /\ UNCHANGED <<owner, pending, logged, done, interrupted, open, nextRun, run,
                 fails, stop, guard, stale, handedOff, adopted>>

\* acceptPrompt saves it, then it goes to the bridge bridgeFor returned,
\* which a stop may have detached meanwhile (the saved copy survives).
ArriveAccept(x) ==
  /\ arr[x] = "accept"
  /\ pending' = pending \cup {x}
  /\ queue' = IF arrRef[x] = bridge THEN Enq(queue, {x}) ELSE queue
  /\ stale' = IF arrRef[x] # bridge /\ stop.pc = "idle" THEN stale \cup {x} ELSE stale
  /\ arr' = [arr EXCEPT ![x] = "done"]
  /\ UNCHANGED <<owner, logged, done, interrupted, open, nextRun, bridge, nextBridge,
                 run, fails, stop, guard, arrRef, handedOff, adopted>>

------------------------------------------------------------------------------
(* The bridge's pump and the run's durable appends                         *)

Pump ==
  /\ bridge # 0 /\ run = None
  /\ \E x \in Prompts :
       /\ queue[x] > 0
       /\ queue' = [queue EXCEPT ![x] = @ - 1]
       /\ run' = [id |-> nextRun, p |-> x, stage |-> "start"]
  /\ nextRun' = nextRun + 1
  /\ UNCHANGED <<owner, pending, logged, done, interrupted, open, bridge, nextBridge,
                 fails, stop, guard, arr, arrRef, stale, handedOff, adopted>>

\* killUnwritable -> stopLocalRun: detach the bridge and, with requeue,
\* drain its queue and in-flight prompt before awaiting cancel()/stop().
\* A failure during a running stop folds into it and restarts it: the second
\* stopLocalRun recovers its own run.
Kill(inFlight) ==
  LET held == {x \in Prompts : queue[x] > 0} \cup inFlight
      \* Fixed: decided now, since a concurrent revive may log a pending item
      \* before the re-queue; pending items are left to revive's replay.
      resend == IF Fixed("resend_logged_only") THEN held \ pending ELSE held
  IN /\ bridge' = 0 /\ queue' = [x \in Prompts |-> 0] /\ run' = None
     /\ stop' = IF ~Fixed("requeue") THEN stop
                ELSE IF stop.pc = "idle"
                  THEN [pc |-> "cancel", held |-> held, resend |-> resend, failed |-> {run.id}, read |-> {}]
                  ELSE [stop EXCEPT !.pc = "cancel", !.held = @ \cup held, !.resend = @ \cup resend, !.failed = @ \cup {run.id}]

\* An append lands while A owns, unless a collision (bounded) hits it.
AppendOk == owner = "A"
Collide == owner = "A" /\ fails < MaxFail

RunStep ==
  /\ run # None
  /\ \/ /\ run.stage = "start" /\ AppendOk
        /\ open' = open \cup {[id |-> run.id, p |-> run.p]}
        /\ run' = [run EXCEPT !.stage = "msg"]
        /\ UNCHANGED <<pending, logged, done, guard, bridge, queue, stop, fails>>
     \/ /\ run.stage = "msg" /\ AppendOk
        /\ logged' = logged \cup {run.p} /\ pending' = pending \ {run.p}
        /\ run' = [run EXCEPT !.stage = "work"]
        /\ UNCHANGED <<open, done, guard, bridge, queue, stop, fails>>
     \/ /\ run.stage = "work" /\ AppendOk
        /\ run' = [run EXCEPT !.stage = "finish"]
        /\ UNCHANGED <<pending, logged, open, done, guard, bridge, queue, stop, fails>>
     \/ /\ run.stage = "finish" /\ AppendOk
        /\ done' = [done EXCEPT ![run.p] = @ + 1]
        /\ open' = {o \in open : o.id # run.id}
        /\ run' = None /\ guard' = FALSE
        /\ UNCHANGED <<pending, logged, bridge, queue, stop, fails>>
     \* A failed append; the turn ran to the end only if it failed at finish.
     \/ /\ ~AppendOk \/ Collide
        /\ fails' = IF owner = "A" THEN fails + 1 ELSE fails
        /\ done' = IF run.stage = "finish" THEN [done EXCEPT ![run.p] = @ + 1] ELSE done
        /\ Kill(IF run.stage = "finish" THEN {} ELSE {run.p})
        /\ UNCHANGED <<pending, logged, open, guard>>
  /\ UNCHANGED <<owner, interrupted, nextRun, nextBridge, arr, arrRef, stale, handedOff, adopted>>

------------------------------------------------------------------------------
(* recoverStoppedRun, one await per step                                   *)

StopCancel ==
  /\ stop.pc = "cancel"
  /\ stop' = [stop EXCEPT !.pc = "check"]
  /\ UNCHANGED <<owner, pending, logged, done, interrupted, open, nextRun, bridge,
                 nextBridge, queue, run, fails, guard, arr, arrRef, stale, handedOff, adopted>>

\* hostedElsewhere: leave the open run to the new owner.
StopCheck ==
  /\ stop.pc = "check"
  /\ stop' = IF owner = "B" THEN NoStop ELSE [stop EXCEPT !.pc = "read"]
  /\ UNCHANGED <<owner, pending, logged, done, interrupted, open, nextRun, bridge,
                 nextBridge, queue, run, fails, guard, arr, arrRef, stale, handedOff, adopted>>

\* await runMarkers(id): as built, danglingRunInfo's latest open run; fixed,
\* the stopped runs themselves, wherever they sit in the log.
StopRead ==
  /\ stop.pc = "read"
  /\ stop' = [stop EXCEPT !.pc = "close",
                !.read = IF Fixed("close_own_run") THEN {o.id : o \in open} \cap stop.failed
                         ELSE IF Latest = 0 THEN {} ELSE {Latest}]
  /\ UNCHANGED <<owner, pending, logged, done, interrupted, open, nextRun, bridge,
                 nextBridge, queue, run, fails, guard, arr, arrRef, stale, handedOff, adopted>>

\* An interrupted RUN_FINISHED for each run it read; a failed append is caught.
StopClose ==
  /\ stop.pc = "close"
  /\ LET hit == {o \in open : o.id \in stop.read}
         lands == AppendOk /\ hit # {}
     IN /\ open' = IF lands THEN open \ hit ELSE open
        /\ interrupted' = IF lands THEN interrupted \cup {o.p : o \in {h \in hit : done[h.p] = 0}}
                          ELSE interrupted
  /\ stop' = [stop EXCEPT !.pc = "requeue"]
  /\ UNCHANGED <<owner, pending, logged, done, nextRun, bridge, nextBridge, queue, run,
                 fails, guard, arr, arrRef, stale, handedOff, adopted>>

\* Re-queue once: bridgeFor (refuse, reuse or revive), then prompt the held
\* items. Already re-queued: keep them in pendingQueue for the next revive.
StopRequeue ==
  /\ stop.pc = "requeue"
  /\ LET Work == stop.held # {} \/ (Fixed("replay_pending") /\ ~(pending \subseteq logged))
     IN \/ /\ ~Work
           /\ UNCHANGED <<pending, guard, bridge, nextBridge, queue>>
        \/ /\ Work /\ guard
           /\ pending' = pending \cup (stop.held \ logged)
           /\ UNCHANGED <<guard, bridge, nextBridge, queue>>
        \/ /\ Work /\ ~guard /\ bridge = 0 /\ owner = "B"
           /\ guard' = TRUE
           /\ UNCHANGED <<pending, bridge, nextBridge, queue>>
        \/ /\ Work /\ ~guard /\ bridge # 0
           /\ guard' = TRUE /\ queue' = Enq(queue, stop.resend)
           /\ UNCHANGED <<pending, bridge, nextBridge>>
        \/ /\ Work /\ ~guard /\ bridge = 0 /\ owner = "A"
           /\ guard' = TRUE
           /\ bridge' = nextBridge /\ nextBridge' = nextBridge + 1
           /\ queue' = Enq(ReviveQueue, stop.resend)
           /\ UNCHANGED pending
  /\ stop' = NoStop
  /\ UNCHANGED <<owner, logged, done, interrupted, open, nextRun, run, fails,
                 arr, arrRef, stale, handedOff, adopted>>

------------------------------------------------------------------------------
(* The other pod. The controller hands off only once A runs no turn (the   *)
(* handover model's stop_before_handover); B then revives, resumes the     *)
(* open run and replays pendingQueue.                                      *)

Handoff ==
  /\ ~handedOff /\ run = None
  /\ owner' = "B" /\ handedOff' = TRUE
  /\ UNCHANGED <<pending, logged, done, interrupted, open, nextRun, bridge,
                 nextBridge, queue, run, fails, stop, guard, arr, arrRef, stale, adopted>>

BAdopt ==
  /\ owner = "B" /\ ~adopted /\ run = None
  \* reconcileDanglingRun: buried orphans close as interrupted; the latest resumes.
  /\ LET last == {o \in open : o.id = Latest}
         resumed == {o.p : o \in {l \in last : done[l.p] = 0}}
         buried == {o.p : o \in {b \in open \ last : done[b.p] = 0}}
         replay == pending \ logged
     IN /\ interrupted' = interrupted \cup (buried \ (resumed \cup replay))
        /\ done' = [x \in Prompts |-> done[x] + (IF x \in resumed \cup replay THEN 1 ELSE 0)]
        /\ logged' = logged \cup replay
  /\ pending' = {} /\ open' = {} /\ adopted' = TRUE
  /\ UNCHANGED <<owner, nextRun, bridge, nextBridge, queue, run, fails, stop,
                 guard, arr, arrRef, stale, handedOff>>

------------------------------------------------------------------------------

Next ==
  \/ \E x \in Prompts : ArriveStart(x) \/ ArriveBridge(x) \/ ArriveAccept(x)
  \/ Pump \/ RunStep
  \/ StopCancel \/ StopCheck \/ StopRead \/ StopClose \/ StopRequeue
  \/ Handoff \/ BAdopt

Spec == Init /\ [][Next]_vars

------------------------------------------------------------------------------
(* Properties                                                              *)

\* No prompt runs to the end twice.
NoDoubleRun == \A x \in Prompts : done[x] <= 1

\* A run A is executing stays open in the log. Closing it clears
\* run_started_at under a live turn.
LiveRunOpen == (run # None /\ run.stage # "start") => \E o \in open : o.id = run.id

\* Every accepted prompt has run, waits somewhere, is in a run the log still
\* has open (a resume drives it), or was visibly closed as interrupted.
NoLoss ==
  \A x \in Accepted :
    \/ done[x] > 0 \/ x \in pending \/ queue[x] > 0 \/ x \in stop.held
    \/ (run # None /\ run.p = x) \/ (\E o \in open : o.p = x) \/ x \in interrupted

\* #1581: with nothing in motion, A owns the conversation and has no bridge,
\* yet the log has a run open or a saved prompt waits. It stays Assigned
\* with run_started_at set and nothing running until another message comes.
\* Exempt: the re-queue-once guard already spent its retry.
Quiet == stop.pc = "idle" /\ \A x \in Prompts : arr[x] \in {"new", "done", "refused"}
NoStrand ==
  (Quiet /\ owner = "A" /\ bridge = 0 /\ ~guard) => (open = {} /\ pending \ stale \subseteq logged)
\* Nor does a saved prompt wait behind an idle, empty bridge.
NoIdleWait ==
  (Quiet /\ owner = "A" /\ run = None /\ ~guard /\ \A x \in Prompts : queue[x] = 0) => pending \ stale \subseteq logged

=============================================================================
