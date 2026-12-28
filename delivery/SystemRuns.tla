---------------------------- MODULE SystemRuns ----------------------------
(* One system task fired by several scheduler replicas. *)
EXTENDS Naturals, FiniteSets

CONSTANTS Fixes, Fires

AllFixes == {"lock_task_row"}
ASSUME Fixes \subseteq AllFixes

Fixed(f) == f \in Fixes

VARIABLES
  pc,       \* per fire: "idle" | "select" | "insert" | "running" | "done"
  running,  \* fires with a `running` row
  lock      \* fixed only: the fire holding the task row lock, or 0

vars == <<pc, running, lock>>

Init == pc = [f \in Fires |-> "idle"] /\ running = {} /\ lock = 0

(* claim_due on any replica launches start_system_run. *)
Launch(f) ==
  /\ pc[f] = "idle" /\ pc' = [pc EXCEPT ![f] = "select"]
  /\ UNCHANGED <<running, lock>>

(* SELECT running runs FOR UPDATE: an empty set locks nothing. Fixed, *)
(* the task row is locked first, so the transaction is serial.       *)
Select(f) ==
  /\ pc[f] = "select"
  /\ Fixed("lock_task_row") => lock = 0
  /\ IF running # {}
       THEN pc' = [pc EXCEPT ![f] = "done"] /\ UNCHANGED lock
       ELSE /\ pc' = [pc EXCEPT ![f] = "insert"]
            /\ lock' = IF Fixed("lock_task_row") THEN f ELSE lock
  /\ UNCHANGED running

(* INSERT the running row and commit. *)
Insert(f) ==
  /\ pc[f] = "insert"
  /\ pc' = [pc EXCEPT ![f] = "running"] /\ running' = running \cup {f}
  /\ lock' = IF lock = f THEN 0 ELSE lock

(* finish_system_run. *)
Finish(f) ==
  /\ pc[f] = "running"
  /\ pc' = [pc EXCEPT ![f] = "done"] /\ running' = running \ {f}
  /\ UNCHANGED lock

Next == \E f \in Fires : Launch(f) \/ Select(f) \/ Insert(f) \/ Finish(f)

Spec == Init /\ [][Next]_vars

(* At most one live run per system task. *)
OneLiveRun == Cardinality(running) <= 1

=============================================================================
