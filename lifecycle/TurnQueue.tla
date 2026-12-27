---------------------------- MODULE TurnQueue ----------------------------
(* One conversation's turn queue in agent-host; one action per await. *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Prompts, Models, Variant, MaxSuspends, MaxCrashes, Nil

ASSUME Variant \in {"asbuilt", "fixed"} /\ Nil \notin Prompts


VARIABLES
  modelOf,   \* model each prompt asks for
  unsent,    \* prompts a client has not sent yet
  arriving,  \* prompt inside inArrivalOrder, or Nil
  accepted,  \* prompts that reached bridge.prompt()
  cur,       \* entry.model, persisted by saveMeta
  live,      \* a bridge exists (e.bridge)
  bmodel,    \* model the live bridge was launched with
  queue,     \* bridge queue (in memory)
  running,   \* runningBatch (in memory)
  saved,     \* pendingQueue (Postgres)
  done,      \* completed prompts
  ranOn,     \* <<prompt, model>> for each completed prompt
  dropped,   \* accepted prompts discarded without running
  suspends, crashes

vars == <<modelOf, unsent, arriving, accepted, cur, live, bmodel, queue,
          running, saved, done, ranOn, dropped, suspends, crashes>>

Range(s) == {s[i] : i \in DOMAIN s}
AsBuilt == Variant = "asbuilt"

Init ==
  /\ modelOf \in [Prompts -> Models]
  /\ unsent = Prompts
  /\ arriving = Nil
  /\ accepted = {}
  /\ cur \in Models
  /\ live = FALSE
  /\ bmodel = cur
  /\ queue = <<>> /\ running = <<>> /\ saved = <<>>
  /\ done = {} /\ ranOn = {} /\ dropped = {}
  /\ suspends = 0 /\ crashes = 0

(* As-built stops a busy bridge, discarding its queue (manager.ts:1131). *)
ArriveSwitch(p) ==
  /\ arriving = Nil /\ p \in unsent
  /\ unsent' = unsent \ {p}
  /\ arriving' = p
  /\ cur' = modelOf[p]
  /\ IF AsBuilt /\ live /\ modelOf[p] # cur
       THEN /\ live' = FALSE
            /\ dropped' = dropped \cup Range(queue) \cup Range(running)
            /\ queue' = <<>> /\ running' = <<>>
       ELSE UNCHANGED <<live, dropped, queue, running>>
  /\ UNCHANGED <<modelOf, accepted, bmodel, saved, done, ranOn, suspends, crashes>>

(* bridgeFor (revive if needed), then bridge.prompt(). *)
ArriveEnqueue ==
  /\ arriving # Nil
  /\ arriving' = Nil
  /\ accepted' = accepted \cup {arriving}
  /\ IF live
       THEN /\ queue' = Append(queue, arriving)
            /\ UNCHANGED <<live, bmodel, saved>>
       ELSE /\ live' = TRUE /\ bmodel' = cur
            /\ queue' = saved \o <<arriving>>
            /\ saved' = <<>>
  /\ UNCHANGED <<modelOf, unsent, cur, running, done, ranOn, dropped, suspends, crashes>>

(* Resume nudge revives with saved prompts. *)
Revive ==
  /\ ~live /\ arriving = Nil /\ saved # <<>>
  /\ live' = TRUE /\ bmodel' = cur
  /\ queue' = saved /\ saved' = <<>>
  /\ UNCHANGED <<modelOf, unsent, arriving, accepted, cur, running, done,
                 ranOn, dropped, suspends, crashes>>

(* Longest prefix of s asking for model m. *)
RECURSIVE Prefix(_, _)
Prefix(s, m) == IF s = <<>> \/ modelOf[Head(s)] # m THEN <<>>
                ELSE <<Head(s)>> \o Prefix(Tail(s), m)

(* As-built coalesces the whole queue into one run. *)
Pump ==
  /\ live /\ running = <<>> /\ queue # <<>>
  /\ LET batch == IF AsBuilt THEN queue ELSE Prefix(queue, bmodel)
     IN /\ batch # <<>>
        /\ running' = batch
        /\ queue' = SubSeq(queue, Len(batch) + 1, Len(queue))
  /\ UNCHANGED <<modelOf, unsent, arriving, accepted, cur, live, bmodel, saved,
                 done, ranOn, dropped, suspends, crashes>>

(* Idle bridge relaunches on the next item's model. *)
Relaunch ==
  /\ ~AsBuilt /\ live /\ running = <<>> /\ queue # <<>>
  /\ modelOf[Head(queue)] # bmodel
  /\ bmodel' = modelOf[Head(queue)]
  /\ UNCHANGED <<modelOf, unsent, arriving, accepted, cur, live, queue, running,
                 saved, done, ranOn, dropped, suspends, crashes>>

Finish ==
  /\ live /\ running # <<>>
  /\ done' = done \cup Range(running)
  /\ ranOn' = ranOn \cup {<<p, bmodel>> : p \in Range(running)}
  /\ running' = <<>>
  /\ UNCHANGED <<modelOf, unsent, arriving, accepted, cur, live, bmodel, queue,
                 saved, dropped, suspends, crashes>>

(* manager.suspend(): drained items go to pendingQueue. *)
Suspend ==
  /\ live /\ suspends < MaxSuspends
  /\ saved' = saved \o running \o queue
  /\ queue' = <<>> /\ running' = <<>>
  /\ live' = FALSE
  /\ suspends' = suspends + 1
  /\ UNCHANGED <<modelOf, unsent, arriving, accepted, cur, bmodel, done, ranOn,
                 dropped, crashes>>

(* Pod death; a failed arrival returns to its caller. *)
Crash ==
  /\ crashes < MaxCrashes
  /\ crashes' = crashes + 1
  /\ live' = FALSE
  /\ queue' = <<>> /\ running' = <<>>
  /\ arriving' = Nil
  /\ unsent' = IF arriving = Nil THEN unsent ELSE unsent \cup {arriving}
  /\ IF AsBuilt
       THEN /\ dropped' = dropped \cup Range(queue) \cup Range(running)
            /\ UNCHANGED saved
       ELSE /\ saved' = saved \o running \o queue
            /\ UNCHANGED dropped
  /\ UNCHANGED <<modelOf, accepted, cur, bmodel, done, ranOn, suspends>>

(* All prompts sent and settled. *)
Terminated ==
  /\ unsent = {} /\ arriving = Nil
  /\ queue = <<>> /\ running = <<>> /\ saved = <<>>

Next ==
  \/ \E p \in Prompts : ArriveSwitch(p)
  \/ ArriveEnqueue \/ Revive \/ Pump \/ Relaunch \/ Finish \/ Suspend \/ Crash
  \/ (Terminated /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

(* Suspend and crash may never happen. *)
FairSpec ==
  /\ Spec
  /\ WF_vars(\E p \in Prompts : ArriveSwitch(p))
  /\ WF_vars(ArriveEnqueue) /\ WF_vars(Revive) /\ WF_vars(Pump)
  /\ WF_vars(Relaunch) /\ WF_vars(Finish)

(* Every accepted prompt eventually completes. *)
EventuallyRuns == \A p \in Prompts : (p \in accepted) ~> (p \in done)

-----------------------------------------------------------------------------
(* Each accepted prompt is in exactly one place. *)
Places == <<Range(queue), Range(running), Range(saved), done>>
Conservation ==
  /\ dropped = {}
  /\ \A p \in accepted :
       Cardinality({i \in 1..4 : p \in Places[i]}) = 1
  /\ Len(queue) = Cardinality(Range(queue))
  /\ Len(saved) = Cardinality(Range(saved))

(* Each prompt ran on the model it asked for. *)
ModelRespected == \A pr \in ranOn : pr[2] = modelOf[pr[1]]

TypeOK ==
  /\ arriving \in Prompts \cup {Nil}
  /\ accepted \subseteq Prompts /\ done \subseteq accepted
=============================================================================
