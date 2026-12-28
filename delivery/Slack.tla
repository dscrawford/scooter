------------------------------ MODULE Slack ------------------------------
(* Slack mentions in one new thread, across webhooks replicas. *)
EXTENDS Naturals, FiniteSets

CONSTANTS Fixes, Replicas, Msgs, Tries

AllFixes == {"shared_dedupe", "upsert_pending", "pending_recheck"}
ASSUME Fixes \subseteq AllFixes

Fixed(f) == f \in Fixes

Pending == "PENDING"
Conv == "conv"
None == "none"

\* One Slack delivery per message and try; a retry follows a slow or failed ack.
Slots == Msgs \X (1..Tries)

VARIABLES
  pc,        \* per slot
  at,        \* per slot: the replica Slack picked
  seen,      \* per replica: event_ids handled (_SEEN_EVENT_IDS)
  dseen,     \* event_ids in the shared table (fixed)
  map,       \* conversation_map row for the thread: None | Pending | Conv
  pend,      \* pending_messages rows: message ids
  got,       \* per slot: pending rows its flush selected
  prompts    \* per message: prompts the agent received

vars == <<pc, at, seen, dseen, map, pend, got, prompts>>

PCs == {"idle", "lookup", "storePend", "readMap", "insertMap", "create",
        "flushRead", "flushDelete", "done", "error"}

TypeOK ==
  /\ pc \in [Slots -> PCs] /\ at \in [Slots -> Replicas \cup {None}]
  /\ map \in {None, Pending, Conv} /\ pend \subseteq Msgs

Init ==
  /\ pc = [s \in Slots |-> "idle"] /\ at = [s \in Slots |-> None]
  /\ seen = [r \in Replicas |-> {}] /\ dseen = {}
  /\ map = None /\ pend = {} /\ got = [s \in Slots |-> {}]
  /\ prompts = [m \in Msgs |-> 0]

Go(s, p) == pc' = [pc EXCEPT ![s] = p]

------------------------------------------------------------------------------

(* handle_slack_event: dedupe, then _handle_mention. *)
Arrive(s, r) ==
  /\ pc[s] = "idle" /\ (s[2] > 1 => pc[<<s[1], s[2] - 1>>] # "idle")
  /\ at' = [at EXCEPT ![s] = r]
  /\ LET dup == IF Fixed("shared_dedupe") THEN s[1] \in dseen ELSE s[1] \in seen[r]
     IN IF dup THEN Go(s, "done") ELSE Go(s, "lookup")
  /\ seen' = [seen EXCEPT ![r] = @ \cup {s[1]}]
  /\ dseen' = dseen \cup {s[1]}
  /\ UNCHANGED <<map, pend, got, prompts>>

(* lookup_conversation. *)
Lookup(s) ==
  /\ pc[s] = "lookup"
  /\ CASE map = Conv    -> Go(s, "done") /\ prompts' = [prompts EXCEPT ![s[1]] = @ + 1]
       [] map = Pending -> Go(s, "storePend") /\ UNCHANGED prompts
       [] OTHER         -> Go(s, "readMap") /\ UNCHANGED prompts
  /\ UNCHANGED <<at, seen, dseen, map, pend, got>>

(* store_pending_message; fixed, conditional on the map still PENDING. *)
StorePend(s) ==
  /\ pc[s] = "storePend" /\ Go(s, "done")
  /\ IF Fixed("pending_recheck") /\ map = Conv
       THEN prompts' = [prompts EXCEPT ![s[1]] = @ + 1] /\ UNCHANGED pend
       ELSE pend' = pend \cup {s[1]} /\ UNCHANGED prompts
  /\ UNCHANGED <<at, seen, dseen, map, got>>

(* store_conversation(PENDING); fixed, an upsert whose loser queues. *)
ReadMap(s) ==
  /\ pc[s] = "readMap"
  /\ IF Fixed("upsert_pending")
       THEN IF map = None THEN map' = Pending /\ Go(s, "create")
                          ELSE Go(s, "storePend") /\ UNCHANGED map
       ELSE IF map = None THEN Go(s, "insertMap") /\ UNCHANGED map
                          ELSE map' = Pending /\ Go(s, "create")
  /\ UNCHANGED <<at, seen, dseen, pend, got, prompts>>

(* The INSERT: a concurrent insert raises IntegrityError. *)
InsertMap(s) ==
  /\ pc[s] = "insertMap"
  /\ IF map = None THEN map' = Pending /\ Go(s, "create")
                   ELSE Go(s, "error") /\ UNCHANGED map
  /\ UNCHANGED <<at, seen, dseen, pend, got, prompts>>

(* create_conversation: the first turn, then _register maps it. *)
Create(s) ==
  /\ pc[s] = "create" /\ Go(s, "flushRead")
  /\ map' = Conv /\ prompts' = [prompts EXCEPT ![s[1]] = @ + 1]
  /\ UNCHANGED <<at, seen, dseen, pend, got>>

(* get_and_clear_pending_messages: SELECT, then DELETE by key. *)
FlushRead(s) ==
  /\ pc[s] = "flushRead" /\ Go(s, "flushDelete")
  /\ got' = [got EXCEPT ![s] = pend]
  /\ UNCHANGED <<at, seen, dseen, map, pend, prompts>>

FlushDelete(s) ==
  /\ pc[s] = "flushDelete" /\ Go(s, "done")
  /\ pend' = {}
  /\ prompts' = [m \in Msgs |-> IF m \in got[s] THEN prompts[m] + 1 ELSE prompts[m]]
  /\ UNCHANGED <<at, seen, dseen, map, got>>

------------------------------------------------------------------------------

Next ==
  \E s \in Slots :
    \/ \E r \in Replicas : Arrive(s, r)
    \/ Lookup(s) \/ StorePend(s) \/ ReadMap(s) \/ InsertMap(s)
    \/ Create(s) \/ FlushRead(s) \/ FlushDelete(s)

Spec == Init /\ [][Next]_vars

(* One Slack message gives at most one prompt. *)
OnePrompt == \A m \in Msgs : prompts[m] <= 1

(* Quiet, with every error retried: each arrived message was prompted. *)
Quiet == \A s \in Slots :
  /\ pc[s] \in {"idle", "done", "error"}
  /\ (pc[s] = "error" /\ s[2] < Tries) => pc[<<s[1], s[2] + 1>>] # "idle"
NoLoss == Quiet => \A m \in Msgs : pc[<<m, 1>>] # "idle" => prompts[m] >= 1

=============================================================================
