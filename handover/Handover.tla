---------------------------- MODULE Handover ----------------------------
(* Placement across pods: two agent-host pods, readiness, crashes, the  *)
(* append fence, and one or more controller replicas acting at once.    *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Fixes, Pods, Ctrls, MaxGen, MaxFlaps, MaxCrashes, MaxTurns, MaxLog, None

AllFixes == {"stop_before_handover", "run_gen_fence"}
ASSUME Fixes \subseteq AllFixes
ASSUME None \notin Pods

Fixed(f) == f \in Fixes

VARIABLES
  \* agent_host.conversations row (phase stays Assigned here)
  host,      \* host_pod, or None
  gen,       \* host_generation
  \* agent-host pods
  ready,     \* readiness, as the controller's pod list sees it
  alive,     \* process is running
  entry,     \* the pod has a live entry/bridge for the conversation
  busy,      \* a turn is running in the sandbox from this pod
  run,       \* id of the pod's current or last run
  rgen,      \* generation the pod saw when the run started
  obs,       \* generation the ownership tracker last saw, 0 if none
  seen,      \* host the tracker last saw, None if none
  flaps, crashes, turns,
  log,       \* conversation_events: the run that wrote each event
  \* conversation-controller replicas
  cpc,       \* [Ctrls -> "read" | "assign"]
  shost, sgen, spick  \* each replica's snapshot and chosen pod

vars == <<host, gen, ready, alive, entry, busy, run, rgen, obs, seen, flaps, crashes, turns,
          log, cpc, shost, sgen, spick>>
row  == <<host, gen>>
pods == <<ready, alive, entry, busy, run, rgen, obs, seen, flaps, crashes, turns>>
ctrl == <<cpc, shost, sgen, spick>>

p0 == CHOOSE p \in Pods : TRUE

TypeOK ==
  /\ host \in Pods \cup {None} /\ gen \in 0..MaxGen
  /\ ready \in [Pods -> BOOLEAN] /\ alive \in [Pods -> BOOLEAN]
  /\ entry \in [Pods -> BOOLEAN] /\ busy \in [Pods -> BOOLEAN]
  /\ obs \in [Pods -> 0..MaxGen] /\ seen \in [Pods -> Pods \cup {None}]
  /\ cpc \in [Ctrls -> {"read", "assign"}]

Init ==
  /\ host = p0 /\ gen = 1
  /\ ready = [p \in Pods |-> TRUE] /\ alive = [p \in Pods |-> TRUE]
  /\ entry = [p \in Pods |-> p = p0] /\ busy = [p \in Pods |-> FALSE]
  /\ run = [p \in Pods |-> 0] /\ rgen = [p \in Pods |-> 0]
  /\ obs = [p \in Pods |-> IF p = p0 THEN 1 ELSE 0]
  /\ seen = [p \in Pods |-> IF p = p0 THEN p0 ELSE None]
  /\ flaps = 0 /\ crashes = 0 /\ turns = 0 /\ log = <<>>
  /\ cpc = [c \in Ctrls |-> "read"] /\ shost = [c \in Ctrls |-> p0]
  /\ sgen = [c \in Ctrls |-> 1] /\ spick = [c \in Ctrls |-> p0]

------------------------------------------------------------------------------
(* agent-host pods *)

(* A prompt routed to the row's host starts a turn. Fixed, the run  *)
(* reads its gen from the row (confirmOwns), and the gaining pod waits *)
(* until no other pod runs a turn.                                       *)
PodStart(p) ==
  /\ alive[p] /\ host = p /\ ~busy[p] /\ turns < MaxTurns
  /\ Fixed("stop_before_handover") => \A q \in Pods \ {p} : ~busy[q]
  /\ entry' = [entry EXCEPT ![p] = TRUE]
  /\ busy' = [busy EXCEPT ![p] = TRUE]
  /\ turns' = turns + 1 /\ run' = [run EXCEPT ![p] = turns + 1]
  /\ rgen' = [rgen EXCEPT ![p] = IF Fixed("run_gen_fence") THEN gen ELSE obs[p]]
  /\ UNCHANGED <<row, ready, alive, obs, seen, flaps, crashes, log, ctrl>>

(* appendEvent: fenced on host_pod = self and the tracker's gen, else *)
(* pod only. A stale seq re-seeds and retries, so only the fence can   *)
(* refuse, which stops the run. Fixed, the run presents its start gen. *)
Presented(p) == IF Fixed("run_gen_fence") THEN rgen[p] ELSE obs[p]

PodAppend(p) ==
  /\ alive[p] /\ busy[p] /\ Len(log) < MaxLog
  /\ IF host = p /\ (Presented(p) = 0 \/ Presented(p) = gen)
       THEN /\ log' = Append(log, run[p]) /\ UNCHANGED busy
       ELSE /\ busy' = [busy EXCEPT ![p] = FALSE] /\ UNCHANGED log
  /\ UNCHANGED <<row, ready, alive, entry, run, rgen, obs, seen, flaps, crashes, turns, ctrl>>

PodTurnDone(p) ==
  /\ alive[p] /\ busy[p]
  /\ busy' = [busy EXCEPT ![p] = FALSE]
  /\ UNCHANGED <<row, ready, alive, entry, run, rgen, obs, seen, flaps, crashes, turns, log, ctrl>>

(* LISTEN delivers the row; a lost conversation's run is stopped.       *)
PodNotify(p) ==
  /\ alive[p] /\ (seen[p] # host \/ obs[p] # gen)
  /\ seen' = [seen EXCEPT ![p] = host]
  /\ obs' = [obs EXCEPT ![p] = gen]
  /\ IF host # p
       THEN /\ busy' = [busy EXCEPT ![p] = FALSE]
            /\ entry' = [entry EXCEPT ![p] = FALSE]
       ELSE UNCHANGED <<busy, entry>>
  /\ UNCHANGED <<row, ready, alive, run, rgen, flaps, crashes, turns, log, ctrl>>

(* Readiness flaps, as on SIGTERM drain or a slow probe; the process    *)
(* and its runs carry on.                                               *)
PodUnready(p) ==
  /\ alive[p] /\ ready[p] /\ flaps < MaxFlaps
  /\ ready' = [ready EXCEPT ![p] = FALSE] /\ flaps' = flaps + 1
  /\ UNCHANGED <<row, alive, entry, busy, run, rgen, obs, seen, crashes, turns, log, ctrl>>

PodReady(p) ==
  /\ alive[p] /\ ~ready[p]
  /\ ready' = [ready EXCEPT ![p] = TRUE]
  /\ UNCHANGED <<row, alive, entry, busy, run, rgen, obs, seen, flaps, crashes, turns, log, ctrl>>

(* The process dies: its runs and memory go with it. *)
PodCrash(p) ==
  /\ alive[p] /\ crashes < MaxCrashes
  /\ alive' = [alive EXCEPT ![p] = FALSE] /\ ready' = [ready EXCEPT ![p] = FALSE]
  /\ busy' = [busy EXCEPT ![p] = FALSE] /\ entry' = [entry EXCEPT ![p] = FALSE]
  /\ obs' = [obs EXCEPT ![p] = 0] /\ seen' = [seen EXCEPT ![p] = None]
  /\ crashes' = crashes + 1
  /\ UNCHANGED <<row, run, rgen, flaps, turns, log, ctrl>>

(* The restarted process resyncs the tracker on connect. *)
PodRestart(p) ==
  /\ ~alive[p]
  /\ alive' = [alive EXCEPT ![p] = TRUE]
  /\ obs' = [obs EXCEPT ![p] = gen] /\ seen' = [seen EXCEPT ![p] = host]
  /\ UNCHANGED <<row, ready, entry, busy, run, rgen, flaps, crashes, turns, log, ctrl>>

------------------------------------------------------------------------------
(* conversation-controller replicas, each running reconcile_once *)

(* Snapshot pods and the row: a host that is not ready is reassigned. *)
CtrlRead(c) ==
  /\ cpc[c] = "read"
  /\ shost' = [shost EXCEPT ![c] = host] /\ sgen' = [sgen EXCEPT ![c] = gen]
  /\ IF (host = None \/ ~ready[host]) /\ gen < MaxGen /\ \E q \in Pods : ready[q]
       THEN \E q \in {q \in Pods : ready[q]} :
              /\ spick' = [spick EXCEPT ![c] = q]
              /\ cpc' = [cpc EXCEPT ![c] = "assign"]
       ELSE UNCHANGED <<cpc, spick>>
  /\ UNCHANGED <<row, pods, log>>

(* set_assignment(pick, sgen + 1) WHERE sgen + 1 > host_generation. *)
CtrlAssign(c) ==
  /\ cpc[c] = "assign"
  /\ IF sgen[c] + 1 > gen
       THEN host' = spick[c] /\ gen' = sgen[c] + 1
       ELSE UNCHANGED row
  /\ cpc' = [cpc EXCEPT ![c] = "read"]
  /\ UNCHANGED <<pods, log, shost, sgen, spick>>

------------------------------------------------------------------------------

Next ==
  \/ \E p \in Pods : \/ PodStart(p) \/ PodAppend(p) \/ PodTurnDone(p)
                     \/ PodNotify(p) \/ PodUnready(p) \/ PodReady(p)
                     \/ PodCrash(p) \/ PodRestart(p)
  \/ \E c \in Ctrls : CtrlRead(c) \/ CtrlAssign(c)

Spec == Init /\ [][Next]_vars

(* The row's generation only rises. *)
GenMonotonic == [][gen' >= gen]_vars

(* At most one pod runs a turn in the conversation's sandbox. *)
OneTurn == \A p, q \in Pods : busy[p] /\ busy[q] => p = q

(* The log never interleaves two runs: once another run writes, the  *)
(* earlier run writes nothing more.                                     *)
NoInterleave ==
  \A i, j, k \in 1..Len(log) :
    (i < j /\ j < k /\ log[i] = log[k]) => log[j] = log[i]

=============================================================================
