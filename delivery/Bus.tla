------------------------------- MODULE Bus -------------------------------
(* Notification bus for one conversation: inbox, waiter, delivery. *)
EXTENDS Naturals, FiniteSets

CONSTANTS Fixes, MaxCrashes, MaxFails, MaxInterrupts

AllFixes == {"ack_after_turn", "requeue_on_interrupt", "dedupe_turn"}
ASSUME Fixes \subseteq AllFixes

Fixed(f) == f \in Fixes

Notes == {"n1", "n2"}
Wanted == {"n1"}   \* notes matching the wait's topic

VARIABLES
  st,       \* per note: "none" | "pending" | "claimed" | "turn" | "waiter"
            \*           | "seen" | "lost"
  turns,    \* per note: turns that carried it
  run,      \* the agent: "running" | "waiting" | "idle"
  tk,       \* a take in flight: "idle" | "filter" | "deliver" | "ack"
  held,     \* notes the taker holds
   \* the take serves an open wait
  crashes, fails, interrupts

vars == <<st, turns, run, tk, held, crashes, fails, interrupts>>

TypeOK ==
  /\ st \in [Notes -> {"none", "pending", "claimed", "turn", "waiter", "seen", "lost"}]
  /\ run \in {"running", "waiting", "idle"}
  /\ tk \in {"idle", "filter", "deliver", "ack"} /\ held \subseteq Notes

Init ==
  /\ st = [n \in Notes |-> "none"] /\ turns = [n \in Notes |-> 0]
  /\ run = "running" /\ tk = "idle" /\ held = {}
  /\ crashes = 0 /\ fails = 0 /\ interrupts = 0

Pending == {n \in Notes : st[n] = "pending"}

(* Claimed notes nobody holds: lost as built, back in the inbox fixed. *)
Drop(ns, fix) ==
  [n \in Notes |-> IF n \in ns THEN (IF Fixed(fix) THEN "pending" ELSE "lost")
                   ELSE st[n]]

------------------------------------------------------------------------------

Arrive(n) ==
  /\ st[n] = "none" /\ st' = [st EXCEPT ![n] = "pending"]
  /\ UNCHANGED <<turns, run, tk, held, crashes, fails, interrupts>>

(* The agent calls wait_for_notification; the wait registers. *)
StartWait ==
  /\ run = "running" /\ run' = "waiting"
  /\ UNCHANGED <<st, turns, tk, held, crashes, fails, interrupts>>

(* The agent's turn ends with nothing open. *)
TurnEnds ==
  /\ run = "running" /\ run' = "idle"
  /\ UNCHANGED <<st, turns, tk, held, crashes, fails, interrupts>>

(* A user message cancels an open wait and starts a turn. *)
Message ==
  /\ run \in {"waiting", "idle"} /\ run' = "running"
  /\ UNCHANGED <<st, turns, tk, held, crashes, fails, interrupts>>

(* takeUndelivered claims all pending; a wait returns off-topic ones. *)
Take ==
  /\ tk = "idle" /\ Pending # {}
  /\ LET w == run = "waiting"
         ns == Pending
     IN /\ ns # {}
        /\ st' = [n \in Notes |-> IF n \in ns THEN "claimed" ELSE st[n]]
        /\ held' = ns
        /\ tk' = IF w THEN "filter" ELSE "deliver"
  /\ UNCHANGED <<turns, run, crashes, fails, interrupts>>

(* Off-topic notes go back; the rest finish the wait, else a turn. *)
Filter ==
  /\ tk = "filter"
  /\ LET keep == held \cap Wanted
     IN IF keep = {}
          THEN /\ st' = [n \in Notes |-> IF n \in held THEN "pending" ELSE st[n]]
               /\ held' = {} /\ tk' = "idle" /\ UNCHANGED run
          ELSE IF run = "waiting"
            THEN /\ st' = [n \in Notes |-> IF n \in keep THEN "waiter"
                                           ELSE IF n \in held THEN "pending" ELSE st[n]]
                 /\ run' = "running" /\ held' = {} /\ tk' = "idle"
            ELSE /\ st' = [n \in Notes |-> IF n \in held \ keep THEN "pending" ELSE st[n]]
                 /\ held' = keep /\ tk' = "deliver" /\ UNCHANGED run
  /\ UNCHANGED <<turns, crashes, fails, interrupts>>

(* deliverTurn: sessions.prompt. Fixed, the turn is durable, then acked. *)
Deliver ==
  /\ tk = "deliver"
  /\ turns' = [n \in Notes |->
                 IF n \in held /\ ~(Fixed("dedupe_turn") /\ turns[n] > 0)
                   THEN turns[n] + 1 ELSE turns[n]]
  /\ run' = "running"
  /\ IF Fixed("ack_after_turn")
       THEN tk' = "ack" /\ UNCHANGED <<st, held>>
       ELSE /\ st' = [n \in Notes |-> IF n \in held THEN "turn" ELSE st[n]]
            /\ held' = {} /\ tk' = "idle"
  /\ UNCHANGED <<crashes, fails, interrupts>>

Ack ==
  /\ tk = "ack"
  /\ st' = [n \in Notes |-> IF n \in held THEN "turn" ELSE st[n]]
  /\ held' = {} /\ tk' = "idle"
  /\ UNCHANGED <<turns, run, crashes, fails, interrupts>>

(* The prompt fails: revive error, conversation ending, pod gone. *)
DeliverFails ==
  /\ tk = "deliver" /\ fails < MaxFails
  /\ st' = Drop(held, "ack_after_turn")
  /\ held' = {} /\ tk' = "idle" /\ fails' = fails + 1
  /\ UNCHANGED <<turns, run, crashes, interrupts>>

(* The wait's result reaches the model. *)
Consume ==
  /\ run = "running" /\ \E n \in Notes : st[n] = "waiter"
  /\ st' = [n \in Notes |-> IF st[n] = "waiter" THEN "seen" ELSE st[n]]
  /\ UNCHANGED <<turns, run, tk, held, crashes, fails, interrupts>>

(* The turn is interrupted before the model sees the wait's result. *)
Interrupt ==
  /\ interrupts < MaxInterrupts /\ \E n \in Notes : st[n] = "waiter"
  /\ st' = Drop({n \in Notes : st[n] = "waiter"}, "requeue_on_interrupt")
  /\ run' = "running" /\ interrupts' = interrupts + 1
  /\ UNCHANGED <<turns, tk, held, crashes, fails>>

(* agent-host restarts; fixed, held claims expire back to the inbox. *)
Crash ==
  /\ crashes < MaxCrashes
  /\ LET s1 == Drop(held, "ack_after_turn")
     IN st' = [n \in Notes |-> IF st[n] = "waiter"
                               THEN (IF Fixed("requeue_on_interrupt") THEN "pending" ELSE "lost")
                               ELSE s1[n]]
  /\ run' = "idle" /\ tk' = "idle" /\ held' = {} /\ crashes' = crashes + 1
  /\ UNCHANGED <<turns, fails, interrupts>>

------------------------------------------------------------------------------

Next ==
  \/ \E n \in Notes : Arrive(n)
  \/ StartWait \/ TurnEnds \/ Message
  \/ Take \/ Filter \/ Deliver \/ Ack \/ DeliverFails
  \/ Consume \/ Interrupt \/ Crash

Spec == Init /\ [][Next]_vars

(* Every notification reaches a waiter the model reads or a turn. *)
NoLoss == \A n \in Notes : st[n] # "lost"

(* No notification is delivered twice. *)
NoDuplicate == \A n \in Notes : turns[n] <= 1

=============================================================================
