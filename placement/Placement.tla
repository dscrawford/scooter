---------------------------- MODULE Placement ----------------------------
(* Placement: row, Sandbox, pod, router, controller; one step per await. *)
EXTENDS Naturals, FiniteSets

CONSTANTS Fixes, MaxGen, MaxSuspends, MaxWakes, MaxClaims

AllFixes == {"fence_ctrl_phase", "fence_host_phase", "claim_on_wake",
             "sandbox_gen"}
ASSUME Fixes \subseteq AllFixes

Fixed(f) == f \in Fixes

VARIABLES
  \* agent_host.conversations row
  phase,     \* "Assigned" | "Suspended"
  hosted,    \* host_pod IS NOT NULL
  gen,       \* host_generation
  \* Sandbox CR
  sb,        \* operatingMode: "Running" | "Suspended"
  sbgen,     \* generation that last set operatingMode
  \* agent-host pod's entry
  status,    \* entry.status: "running" | "suspended"
  mygen,     \* generation the pod believes it holds
  busy,      \* a turn is running in the sandbox
  inflight,  \* fire-and-forget setPhase writes: <<phase, gen>>
  suspends, wakes,
  \* conversation-router
  rpc,       \* "idle" | "claim" | "resume"
  rseen,     \* generation read by Lookup
  rgen,      \* generation the claim won
  claims,
  \* conversation-controller (one leader)
  cpc,       \* "readSb" | "readRows" | action in progress
  ssb, ssbgen, sphase, shost, sgen,  \* this tick's snapshot
  prevGen,   \* _prev_gen: generation seen last tick, 0 if none
  confirms,  \* zombie sightings in a row
  zkills     \* zombie repairs performed

vars == <<phase, hosted, gen, sb, sbgen, status, mygen, busy, inflight, suspends,
          wakes, rpc, rseen, rgen, claims, cpc, ssb, ssbgen, sphase, shost, sgen,
          prevGen, confirms, zkills>>
pod    == <<status, mygen, busy, suspends, wakes>>
router == <<rpc, rseen, rgen, claims>>
ctrl   == <<cpc, ssb, ssbgen, sphase, shost, sgen, prevGen, confirms, zkills>>
row    == <<phase, hosted, gen>>

Phases == {"Assigned", "Suspended"}
Modes  == {"Running", "Suspended"}

TypeOK ==
  /\ phase \in Phases /\ hosted \in BOOLEAN /\ gen \in 0..MaxGen
  /\ sb \in Modes /\ status \in {"running", "suspended"}
  /\ mygen \in 0..MaxGen /\ busy \in BOOLEAN
  /\ inflight \subseteq (Phases \X (0..MaxGen))
  /\ rpc \in {"idle", "claim", "resume"}
  /\ cpc \in {"readSb", "readRows", "mark", "release", "detach", "zkill",
              "assign", "assignPhase"}
  /\ confirms \in 0..2

(* A conversation hosted on the pod with a running sandbox, idle. *)
Init ==
  /\ phase = "Assigned" /\ hosted = TRUE /\ gen = 1
  /\ sb = "Running" /\ sbgen = 1
  /\ status = "running" /\ mygen = 1 /\ busy = FALSE /\ inflight = {}
  /\ suspends = 0 /\ wakes = 0
  /\ rpc = "idle" /\ rseen = 0 /\ rgen = 0 /\ claims = 0
  /\ cpc = "readSb" /\ ssb = "Running" /\ ssbgen = 0 /\ sphase = "Assigned"
  /\ shost = TRUE /\ sgen = 0 /\ prevGen = 0 /\ confirms = 0 /\ zkills = 0

(* agent-host setPhase: unconditional, or fenced on gen. *)
HostWrite(p, g) ==
  IF Fixed("fence_host_phase") THEN (IF gen = g THEN p ELSE phase) ELSE p

------------------------------------------------------------------------------
(* agent-host pod *)

(* A prompt starts a turn on the running sandbox. *)
PodPrompt ==
  /\ status = "running" /\ sb = "Running" /\ ~busy
  /\ busy' = TRUE
  /\ UNCHANGED <<row, sb, sbgen, status, mygen, inflight, suspends, wakes, router, ctrl>>

PodTurnDone ==
  /\ busy /\ busy' = FALSE
  /\ UNCHANGED <<row, sb, sbgen, status, mygen, inflight, suspends, wakes, router, ctrl>>

(* Idle sweep: suspend() stops the sandbox, then publishes Suspended. *)
PodSuspend ==
  /\ status = "running" /\ ~busy /\ suspends < MaxSuspends
  /\ sb' = "Suspended" /\ sbgen' = mygen /\ status' = "suspended"
  /\ inflight' = inflight \cup {<<"Suspended", mygen>>}
  /\ suspends' = suspends + 1
  /\ UNCHANGED <<row, mygen, busy, wakes, router, ctrl>>

(* bridgeFor() revives locally; fixed, it claims the row first. *)
PodWake ==
  /\ status = "suspended" /\ wakes < MaxWakes /\ rpc = "idle"
  /\ wakes' = wakes + 1
  /\ IF Fixed("claim_on_wake")
       THEN /\ gen < MaxGen
            /\ gen' = gen + 1 /\ hosted' = TRUE /\ phase' = "Assigned"
            /\ rpc' = "resume" /\ rgen' = gen + 1
            /\ UNCHANGED <<sb, sbgen, status, mygen, busy, inflight, rseen, claims>>
       ELSE /\ sb' = "Running" /\ sbgen' = gen /\ status' = "running"
            /\ busy' = TRUE
            /\ mygen' = gen
            /\ inflight' = inflight \cup {<<"Assigned", gen>>}
            /\ UNCHANGED <<row, router>>
  /\ UNCHANGED <<suspends, ctrl>>

(* A fire-and-forget setPhase lands, in any order. *)
Deliver(m) ==
  /\ m \in inflight
  /\ inflight' = inflight \ {m}
  /\ phase' = HostWrite(m[1], m[2])
  /\ UNCHANGED <<hosted, gen, sb, sbgen, status, mygen, busy, suspends, wakes, router, ctrl>>

------------------------------------------------------------------------------
(* conversation-router *)

(* A prompt for a suspended or unhosted row: Lookup. *)
RouterLookup ==
  /\ rpc = "idle" /\ claims < MaxClaims
  /\ phase = "Suspended" \/ ~hosted
  /\ rpc' = "claim" /\ rseen' = gen /\ claims' = claims + 1
  /\ UNCHANGED <<row, sb, sbgen, pod, inflight, rgen, ctrl>>

(* claimSQL: CAS on host_generation = seen, +1, phase Assigned. *)
RouterClaim ==
  /\ rpc = "claim"
  /\ IF gen = rseen /\ gen < MaxGen
       THEN /\ gen' = gen + 1 /\ hosted' = TRUE /\ phase' = "Assigned"
            /\ rpc' = "resume" /\ rgen' = gen + 1
       ELSE /\ rpc' = "idle" /\ UNCHANGED <<row, rgen>>
  /\ UNCHANGED <<sb, sbgen, pod, inflight, rseen, claims, ctrl>>

(* The claimed pod resumes the sandbox and starts the turn. *)
PodRevive ==
  /\ rpc = "resume" /\ rpc' = "idle"
  /\ IF status = "suspended"
       THEN /\ sb' = "Running" /\ sbgen' = rgen /\ status' = "running"
            /\ busy' = TRUE
            /\ mygen' = rgen
            /\ inflight' = inflight \cup {<<"Assigned", rgen>>}
       ELSE /\ mygen' = rgen
            /\ UNCHANGED <<sb, sbgen, status, busy, inflight>>
  /\ UNCHANGED <<row, suspends, wakes, rseen, rgen, claims, ctrl>>

------------------------------------------------------------------------------
(* conversation-controller: reconcile_once, one tick at a time *)

(* list_sandboxes() runs before list_states(). *)
CtrlReadSb ==
  /\ cpc = "readSb" /\ cpc' = "readRows" /\ ssb' = sb /\ ssbgen' = sbgen
  /\ UNCHANGED <<row, sb, sbgen, pod, inflight, router, sphase, shost, sgen,
                 prevGen, confirms, zkills>>

(* Snapshot the row and pick reconcile()'s action. *)
CtrlReadRows ==
  LET zombie == phase = "Suspended" /\ ~hosted /\ ssb = "Running"
      \* Fixed: sandbox must be suspended at this generation.
      drift == phase # "Suspended" /\ ssb = "Suspended" /\ prevGen = gen
               /\ (~Fixed("sandbox_gen") \/ ssbgen = gen)
      act == CASE drift
                    -> "mark"
               [] phase = "Suspended" /\ hosted -> "detach"
               [] zombie /\ confirms >= 1 -> "zkill"
               [] phase = "Assigned" /\ ~hosted /\ gen < MaxGen -> "assign"
               [] OTHER -> "readSb"
  IN /\ cpc = "readRows"
     /\ sphase' = phase /\ shost' = hosted /\ sgen' = gen
     /\ cpc' = act
     /\ prevGen' = gen
     /\ confirms' = IF zombie THEN (IF confirms < 2 THEN confirms + 1 ELSE 2) ELSE 0
     /\ UNCHANGED <<row, sb, sbgen, pod, inflight, router, ssb, ssbgen, zkills>>

(* rows.set_phase(Suspended); fixed, fenced and merged with release. *)
CtrlMark ==
  /\ cpc = "mark"
  /\ IF Fixed("fence_ctrl_phase")
       THEN /\ IF gen = sgen THEN phase' = "Suspended" /\ hosted' = FALSE
                             ELSE UNCHANGED <<phase, hosted>>
            /\ cpc' = "readSb"
       ELSE /\ phase' = "Suspended" /\ cpc' = "release"
            /\ UNCHANGED hosted
  /\ UNCHANGED <<gen, sb, sbgen, pod, inflight, router, ssb, ssbgen, sphase, shost, sgen,
                 prevGen, confirms, zkills>>

(* rows.release_assignment(gen): WHERE gen >= host_generation. *)
Release ==
  /\ hosted' = IF sgen >= gen THEN FALSE ELSE hosted
  /\ cpc' = "readSb"
  /\ UNCHANGED <<phase, gen, sb, sbgen, pod, inflight, router, ssb, ssbgen, sphase, shost,
                 sgen, prevGen, confirms, zkills>>

CtrlRelease == cpc = "release" /\ Release
CtrlDetach  == cpc = "detach" /\ Release

(* Zombie repair; fixed, the patch requires the Sandbox as read. *)
CtrlZombieKill ==
  /\ cpc = "zkill" /\ zkills < 1
  /\ IF ~Fixed("sandbox_gen") \/ (sb = ssb /\ sbgen = ssbgen)
       THEN sb' = "Suspended" /\ zkills' = zkills + 1
       ELSE UNCHANGED <<sb, zkills>>
  /\ confirms' = 0 /\ cpc' = "readSb"
  /\ UNCHANGED <<row, sbgen, pod, inflight, router, ssb, ssbgen, sphase, shost,
                 sgen, prevGen>>

(* set_assignment(gen + 1) WHERE gen > host_generation, then set_phase. *)
CtrlAssign ==
  /\ cpc = "assign"
  /\ IF sgen + 1 > gen
       THEN gen' = sgen + 1 /\ hosted' = TRUE /\ cpc' = "assignPhase"
       ELSE cpc' = "readSb" /\ UNCHANGED <<gen, hosted>>
  /\ UNCHANGED <<phase, sb, sbgen, pod, inflight, router, ssb, ssbgen, sphase, shost, sgen,
                 prevGen, confirms, zkills>>

CtrlAssignPhase ==
  /\ cpc = "assignPhase"
  /\ phase' = IF ~Fixed("fence_ctrl_phase") \/ gen = sgen + 1
                THEN "Assigned" ELSE phase
  /\ cpc' = "readSb"
  /\ UNCHANGED <<hosted, gen, sb, sbgen, pod, inflight, router, ssb, ssbgen, sphase, shost,
                 sgen, prevGen, confirms, zkills>>

------------------------------------------------------------------------------

Next ==
  \/ PodPrompt \/ PodTurnDone \/ PodSuspend \/ PodWake \/ PodRevive
  \/ \E m \in inflight : Deliver(m)
  \/ RouterLookup \/ RouterClaim
  \/ CtrlReadSb \/ CtrlReadRows \/ CtrlMark \/ CtrlRelease \/ CtrlDetach
  \/ CtrlZombieKill \/ CtrlAssign \/ CtrlAssignPhase

Spec == Init /\ [][Next]_vars

(* The controller never suspends a sandbox in the middle of a turn. *)
NoKillMidTurn == busy => sb = "Running"

=============================================================================
