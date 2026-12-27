---------------------------- MODULE TurnQueue ----------------------------
(* One conversation's turn queue in agent-host; one action per await. *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Prompts, Models, Texts, DistinctTexts, Fixes,
          MaxSuspends, MaxCrashes, Nil

AllFixes == {"defer_switch", "durable_queue", "per_item_model",
             "serial_suspend", "dedupe_by_id"}
ASSUME Fixes \subseteq AllFixes /\ Nil \notin Prompts

VARIABLES
  modelOf,   \* model each prompt asks for
  textOf,    \* text each prompt carries
  unsent,    \* prompts a client has not sent yet
  arriving,  \* prompt inside inArrivalOrder, or Nil
  accepted,  \* prompts that reached bridge.prompt()
  cur,       \* entry.model, persisted by saveMeta
  live,      \* entry.bridge is set
  closed,    \* that bridge has been stopped
  bmodel,    \* model the live bridge was launched with
  queue,     \* bridge queue (in memory)
  running,   \* runningBatch (in memory)
  inflight,  \* batch the current run is executing
  saved,     \* pendingQueue (Postgres)
  runs,      \* times each prompt completed
  ranOn,     \* <<prompt, model>> for each completed run
  sphase,    \* suspend() progress: none, draining or stopping
  suspends, crashes

vars == <<modelOf, textOf, unsent, arriving, accepted, cur, live, closed,
          bmodel, queue, running, inflight, saved, runs, ranOn, sphase,
          suspends, crashes>>

Fixed(f) == f \in Fixes
Range(s) == {s[i] : i \in DOMAIN s}
(* t's items not already in s, appended to s. *)
RECURSIVE AppendNew(_, _)
AppendNew(s, t) == IF t = <<>> THEN s
                   ELSE AppendNew(IF Head(t) \in Range(s) THEN s
                                  ELSE Append(s, Head(t)), Tail(t))


Init ==
  /\ modelOf \in [Prompts -> Models]
  /\ textOf \in [Prompts -> Texts]
  /\ DistinctTexts => \A p, q \in Prompts : p # q => textOf[p] # textOf[q]
  /\ unsent = Prompts /\ arriving = Nil /\ accepted = {}
  /\ cur \in Models /\ bmodel = cur
  /\ live = FALSE /\ closed = FALSE
  /\ queue = <<>> /\ running = <<>> /\ inflight = <<>> /\ saved = <<>>
  /\ runs = [p \in Prompts |-> 0] /\ ranOn = {}
  /\ sphase = "none" /\ suspends = 0 /\ crashes = 0

(* Saved items to replay; as-built skips any text already run (3a). *)
Replay(s) ==
  LET skip(p) == IF Fixed("dedupe_by_id") THEN runs[p] > 0
                 ELSE \E q \in Prompts : runs[q] > 0 /\ textOf[q] = textOf[p]
      RECURSIVE F(_)
      F(t) == IF t = <<>> THEN <<>>
              ELSE (IF skip(Head(t)) THEN <<>> ELSE <<Head(t)>>) \o F(Tail(t))
  IN F(s)

(* As-built stops a busy bridge, discarding its queue (manager.ts:1131). *)
ArriveSwitch(p) ==
  /\ arriving = Nil /\ p \in unsent
  /\ unsent' = unsent \ {p}
  /\ arriving' = p
  /\ cur' = modelOf[p]
  /\ IF ~Fixed("defer_switch") /\ live /\ ~closed /\ sphase = "none"
        /\ modelOf[p] # cur
       THEN /\ live' = FALSE
            /\ queue' = <<>> /\ running' = <<>> /\ inflight' = <<>>
       ELSE UNCHANGED <<live, queue, running, inflight>>
  /\ UNCHANGED <<modelOf, textOf, accepted, closed, bmodel, saved, runs,
                 ranOn, sphase, suspends, crashes>>

(* bridgeFor (revive if needed), then bridge.prompt(). *)
ArriveEnqueue ==
  /\ arriving # Nil
  /\ arriving' = Nil
  /\ accepted' = accepted \cup {arriving}
  /\ CASE live /\ closed /\ Fixed("serial_suspend") ->
            /\ saved' = Append(saved, arriving)
            /\ UNCHANGED <<live, closed, bmodel, queue>>
       [] live ->
            /\ queue' = Append(queue, arriving)
            /\ UNCHANGED <<live, closed, bmodel, saved>>
       [] OTHER ->
            /\ live' = TRUE /\ closed' = FALSE /\ bmodel' = cur
            /\ queue' = Replay(saved) \o <<arriving>>
            /\ saved' = <<>>
  /\ UNCHANGED <<modelOf, textOf, unsent, cur, running, inflight, runs, ranOn,
                 sphase, suspends, crashes>>

(* Resume nudge revives with saved prompts. *)
Revive ==
  /\ ~live /\ arriving = Nil /\ sphase = "none" /\ saved # <<>>
  /\ live' = TRUE /\ closed' = FALSE /\ bmodel' = cur
  /\ queue' = Replay(saved) /\ saved' = <<>>
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, running,
                 inflight, runs, ranOn, sphase, suspends, crashes>>

(* Longest prefix of s asking for model m. *)
RECURSIVE Prefix(_, _)
Prefix(s, m) == IF s = <<>> \/ modelOf[Head(s)] # m THEN <<>>
                ELSE <<Head(s)>> \o Prefix(Tail(s), m)

(* As-built coalesces the whole queue into one run. *)
Pump ==
  /\ live /\ ~closed /\ inflight = <<>> /\ queue # <<>>
  /\ LET batch == IF Fixed("per_item_model") THEN Prefix(queue, bmodel)
                  ELSE queue
     IN /\ batch # <<>>
        /\ running' = batch /\ inflight' = batch
        /\ queue' = SubSeq(queue, Len(batch) + 1, Len(queue))
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, live, closed,
                 bmodel, saved, runs, ranOn, sphase, suspends, crashes>>

(* Idle bridge relaunches on the next item's model. *)
Relaunch ==
  /\ Fixed("per_item_model")
  /\ live /\ ~closed /\ inflight = <<>> /\ queue # <<>>
  /\ modelOf[Head(queue)] # bmodel
  /\ bmodel' = modelOf[Head(queue)]
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, live, closed,
                 queue, running, inflight, saved, runs, ranOn, sphase,
                 suspends, crashes>>

Finish ==
  /\ live /\ ~closed /\ inflight # <<>>
  /\ runs' = [p \in Prompts |-> IF p \in Range(inflight) THEN runs[p] + 1
                                ELSE runs[p]]
  /\ ranOn' = ranOn \cup {<<p, bmodel>> : p \in Range(inflight)}
  /\ inflight' = <<>>
  /\ running' = IF running = inflight THEN <<>> ELSE running
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, live, closed,
                 bmodel, queue, saved, sphase, suspends, crashes>>

(* manager.suspend() starts; it is not inside inArrivalOrder. *)
SuspendBegin ==
  /\ live /\ ~closed /\ sphase = "none" /\ suspends < MaxSuspends
  /\ sphase' = "draining" /\ suspends' = suspends + 1
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, live, closed,
                 bmodel, queue, running, inflight, saved, runs, ranOn, crashes>>

(* One drainQueue() then await saveMeta; the run keeps going. *)
SuspendDrain ==
  /\ sphase = "draining" /\ (queue # <<>> \/ running # <<>>)
  /\ saved' = saved \o running \o queue
  /\ queue' = <<>> /\ running' = <<>>
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, live, closed,
                 bmodel, inflight, runs, ranOn, sphase, suspends, crashes>>

(* Queue empty: bridge.stop() kills the run, then awaits teardown. *)
SuspendStop ==
  /\ sphase = "draining" /\ queue = <<>> /\ running = <<>>
  /\ closed' = TRUE /\ inflight' = <<>> /\ sphase' = "stopping"
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, live, bmodel,
                 queue, running, saved, runs, ranOn, suspends, crashes>>

(* entry.bridge = undefined; prompts queued on the closed bridge vanish. *)
SuspendFinish ==
  /\ sphase = "stopping"
  /\ live' = FALSE /\ closed' = FALSE /\ sphase' = "none"
  /\ queue' = <<>> /\ running' = <<>>
  /\ UNCHANGED <<modelOf, textOf, unsent, arriving, accepted, cur, bmodel,
                 inflight, saved, runs, ranOn, suspends, crashes>>

(* Pod death; a failed arrival returns to its caller. *)
Crash ==
  /\ crashes < MaxCrashes
  /\ crashes' = crashes + 1
  /\ live' = FALSE /\ closed' = FALSE /\ sphase' = "none"
  /\ queue' = <<>> /\ running' = <<>> /\ inflight' = <<>>
  /\ arriving' = Nil
  /\ unsent' = IF arriving = Nil THEN unsent ELSE unsent \cup {arriving}
  /\ saved' = IF Fixed("durable_queue")
              THEN AppendNew(saved, inflight \o running \o queue)
              ELSE saved
  /\ UNCHANGED <<modelOf, textOf, accepted, cur, bmodel, runs, ranOn, suspends>>

(* All prompts sent and settled. *)
Terminated ==
  /\ unsent = {} /\ arriving = Nil /\ sphase = "none"
  /\ queue = <<>> /\ running = <<>> /\ inflight = <<>> /\ saved = <<>>

Next ==
  \/ \E p \in Prompts : ArriveSwitch(p)
  \/ ArriveEnqueue \/ Revive \/ Pump \/ Relaunch \/ Finish
  \/ SuspendBegin \/ SuspendDrain \/ SuspendStop \/ SuspendFinish \/ Crash
  \/ (Terminated /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

(* Suspend and crash may never start. *)
FairSpec ==
  /\ Spec
  /\ WF_vars(\E p \in Prompts : ArriveSwitch(p))
  /\ WF_vars(ArriveEnqueue) /\ WF_vars(Revive) /\ WF_vars(Pump)
  /\ WF_vars(Relaunch) /\ WF_vars(Finish)
  /\ WF_vars(SuspendDrain) /\ WF_vars(SuspendStop) /\ WF_vars(SuspendFinish)

-----------------------------------------------------------------------------
Where == Range(queue) \cup Range(running) \cup Range(inflight) \cup Range(saved)

(* No accepted prompt disappears before it runs. *)
NoLoss == \A p \in accepted : runs[p] > 0 \/ p \in Where

(* No prompt runs to completion twice. *)
NoDoubleRun == \A p \in Prompts : runs[p] <= 1

(* Each prompt ran on the model it asked for. *)
ModelRespected == \A pr \in ranOn : pr[2] = modelOf[pr[1]]

(* Every accepted prompt eventually completes. *)
EventuallyRuns == \A p \in Prompts : (p \in accepted) ~> (runs[p] > 0)

TypeOK ==
  /\ arriving \in Prompts \cup {Nil}
  /\ sphase \in {"none", "draining", "stopping"}
  /\ accepted \subseteq Prompts
=============================================================================
