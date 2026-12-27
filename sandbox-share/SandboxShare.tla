--------------------------- MODULE SandboxShare ---------------------------
(* A root R and subagent C sharing one sandbox on one pod. *)
EXTENDS Naturals

CONSTANTS Fixes, MaxPrompts, MaxSends, MaxRestarts, MaxStops, MaxSweeps,
          MaxChildSuspends, MaxCrashes

AllFixes == {"sandbox_gate", "finishing_gate", "notice_dedupe"}
ASSUME Fixes \subseteq AllFixes

Fixed(f) == f \in Fixes

Convs == {"R", "C"}
None == "none"

VARIABLES
  \* per conversation (manager.ts Entry and its bridge)
  status,    \* "running" | "suspended" | "ended"
  pre,       \* prompts inside prompt()'s awaits, not yet in the bridge queue
  q,         \* bridge queue
  busy,      \* a run is in flight
  ran,       \* C has finished a run
  stopAfter, \* conversation whose stop_sandbox deferred a suspend, or None
  \* the Sandbox
  sb,        \* operatingMode: "Running" | "Suspended"
  gate,      \* fixed only: "none" | "restart" | "stop" | "suspend"
  gby,       \* conversation holding the gate, or None
  \* sandbox operations in flight
  rst, rby,  \* restartSandbox: "idle" | "pre", and its caller
  stp, sby,  \* stopSandbox: "idle" | "pre", and its caller
  sw,        \* suspend(R) via sweepIdle or a deferred stop:
             \*   "idle" | "final" (sweep only) | "stopping"
  \* subagent completion (index.ts reportCompletion)
  rp,        \* "idle" | "read" | "publish" | "end"
  notified,  \* the in-memory notify-once set holds C
  published, \* the bus already holds C's finish notice (dedupe fix)
  notices,   \* finish notices the parent received
  \* outcomes and bounds
  killed,    \* a sandbox cycle hit another conversation's run
  lost,      \* end(C) dropped work the parent had been told was sent
  prompts, sends, restarts, stops, sweeps, csusp, crashes

vars == <<status, pre, q, busy, ran, stopAfter, sb, gate, gby, rst, rby, stp, sby,
          sw, rp, notified, published, notices, killed, lost, prompts, sends,
          restarts, stops, sweeps, csusp, crashes>>
conv   == <<status, pre, q, busy, ran, stopAfter>>
ops    == <<sb, gate, gby, rst, rby, stp, sby, sw>>
report == <<rp, notified, published, notices>>
bounds == <<prompts, sends, restarts, stops, sweeps, csusp, crashes>>

TypeOK ==
  /\ status \in [Convs -> {"running", "suspended", "ended"}]
  /\ busy \in [Convs -> BOOLEAN] /\ sb \in {"Running", "Suspended"}
  /\ gate \in {"none", "restart", "stop", "suspend"}
  /\ rst \in {"idle", "pre"} /\ stp \in {"idle", "pre"}
  /\ sw \in {"idle", "final", "stopping"}
  /\ rp \in {"idle", "read", "publish", "end"}

(* The child was spawned and is running its task. *)
Init ==
  /\ status = [c \in Convs |-> "running"]
  /\ pre = [c \in Convs |-> 0] /\ q = [c \in Convs |-> 0]
  /\ busy = [c \in Convs |-> c = "C"] /\ ran = FALSE /\ stopAfter = None
  /\ sb = "Running" /\ gate = "none" /\ gby = None
  /\ rst = "idle" /\ rby = None /\ stp = "idle" /\ sby = None /\ sw = "idle"
  /\ rp = "idle" /\ notified = FALSE /\ published = FALSE /\ notices = 0
  /\ killed = FALSE /\ lost = FALSE
  /\ prompts = 0 /\ sends = 0 /\ restarts = 0 /\ stops = 0 /\ sweeps = 0
  /\ csusp = 0 /\ crashes = 0

(* busy(): a run in flight or queued. *)
Busy(c) == busy[c] \/ q[c] > 0

(* otherBusyOnSandbox(root, self). *)
OtherBusy(self) == \E d \in Convs \ {self} : status[d] # "ended" /\ Busy(d)

(* Fixed: an operation holds the sandbox against other runs. *)
Free(c) == ~Fixed("sandbox_gate") \/ gate = "none" \/ gby = c

Take(g, c) == IF Fixed("sandbox_gate") THEN gate' = g /\ gby' = c
                                       ELSE UNCHANGED <<gate, gby>>
Release == gate' = "none" /\ gby' = None

(* The pod is cycled: any run other than `allowed` is cut off. *)
Cycle(allowed) ==
  killed' = (killed \/ \E d \in Convs \ allowed : status[d] # "ended" /\ busy[d])

(* Fixed: a subagent the reaper is ending takes no work. *)
Finishing == Fixed("finishing_gate") /\ rp \in {"publish", "end"}

------------------------------------------------------------------------------
(* Prompts and runs *)

(* A prompt arrives (user, bus) and enters prompt()'s awaits. *)
Prompt(c) ==
  /\ prompts < MaxPrompts /\ status[c] # "ended"
  /\ c = "C" => ~Finishing
  \* R's own suspend versus its prompts is the lifecycle model's job.
  /\ c = "R" => sw = "idle"
  /\ pre' = [pre EXCEPT ![c] = @ + 1] /\ prompts' = prompts + 1
  /\ UNCHANGED <<status, q, busy, ran, stopAfter, ops, report, killed, lost,
                 sends, restarts, stops, sweeps, csusp, crashes>>

(* bridgeFor revives a suspended entry; a subagent wakes its root. *)
Enqueue(c) ==
  /\ pre[c] > 0 /\ status[c] # "ended"
  /\ c = "R" => sw = "idle"
  /\ status[c] = "suspended" => ~(Fixed("sandbox_gate") /\ gate = "suspend")
  /\ LET wakeRoot == status[c] = "suspended" /\ status["R"] = "suspended"
     IN /\ status' = [d \in Convs |->
                        IF d = c \/ (d = "R" /\ wakeRoot) THEN "running" ELSE status[d]]
        /\ sb' = IF wakeRoot THEN "Running" ELSE sb
  /\ pre' = [pre EXCEPT ![c] = @ - 1] /\ q' = [q EXCEPT ![c] = @ + 1]
  /\ UNCHANGED <<busy, ran, stopAfter, gate, gby, rst, rby, stp, sby, sw, report,
                 killed, lost, bounds>>

(* A queued prompt starts a run; its first exec heals a stopped pod. *)
StartRun(c) ==
  /\ q[c] > 0 /\ ~busy[c] /\ status[c] = "running" /\ Free(c)
  /\ q' = [q EXCEPT ![c] = @ - 1] /\ busy' = [busy EXCEPT ![c] = TRUE]
  /\ sb' = "Running"
  /\ UNCHANGED <<status, pre, ran, stopAfter, gate, gby, rst, rby, stp, sby, sw,
                 report, killed, lost, bounds>>

(* RUN_FINISHED; a deferred stop runs finishDeferredStop's check. *)
RunDone(c) ==
  /\ busy[c]
  /\ busy' = [busy EXCEPT ![c] = FALSE]
  /\ ran' = (ran \/ c = "C")
  /\ IF stopAfter = c
       THEN /\ stopAfter' = None
            /\ IF sw = "idle" /\ status["R"] = "running" /\ ~OtherBusy(c) /\ q[c] = 0
                  /\ (Fixed("sandbox_gate") => gate = "none")
                 THEN sw' = "stopping" /\ Take("suspend", None)
                 ELSE UNCHANGED <<sw, gate, gby>>
       ELSE UNCHANGED <<stopAfter, sw, gate, gby>>
  /\ UNCHANGED <<status, pre, q, sb, rst, rby, stp, sby, report, killed, lost, bounds>>

------------------------------------------------------------------------------
(* restartSandbox: busy check, CR reads, then the forced cycle. *)

RestartBegin(c) ==
  /\ rst = "idle" /\ restarts < MaxRestarts /\ busy[c] /\ status[c] = "running"
  /\ ~OtherBusy(c) /\ Free(c) /\ (Fixed("sandbox_gate") => gate = "none")
  /\ rst' = "pre" /\ rby' = c /\ restarts' = restarts + 1
  /\ stopAfter' = None \* clearDeferredStops
  /\ Take("restart", c)
  /\ UNCHANGED <<status, pre, q, busy, ran, sb, stp, sby, sw, report, killed, lost,
                 prompts, sends, stops, sweeps, csusp, crashes>>

RestartCycle ==
  /\ rst = "pre"
  /\ Cycle({rby}) /\ sb' = "Running"
  /\ rst' = "idle" /\ rby' = None
  /\ IF gate = "restart" THEN Release ELSE UNCHANGED <<gate, gby>>
  /\ UNCHANGED <<conv, stp, sby, sw, report, lost, bounds>>

------------------------------------------------------------------------------
(* stopSandbox mid-run: check, await pendingRestart, then stop. *)

StopBegin(c) ==
  /\ stp = "idle" /\ stops < MaxStops /\ busy[c] /\ status["R"] = "running"
  /\ ~OtherBusy(c) /\ Free(c) /\ (Fixed("sandbox_gate") => gate = "none")
  /\ stp' = "pre" /\ sby' = c /\ stops' = stops + 1
  /\ Take("stop", c)
  /\ UNCHANGED <<conv, sb, rst, rby, sw, report, killed, lost,
                 prompts, sends, restarts, sweeps, csusp, crashes>>

StopCycle ==
  /\ stp = "pre"
  /\ Cycle({sby}) /\ sb' = "Suspended" /\ stopAfter' = sby
  /\ stp' = "idle" /\ sby' = None
  /\ IF gate = "stop" THEN Release ELSE UNCHANGED <<gate, gby>>
  /\ UNCHANGED <<status, pre, q, busy, ran, rst, rby, sw, report, lost, bounds>>

------------------------------------------------------------------------------
(* sweepIdle(R): check, awaits, re-check, then suspend(R). *)

SweepCheck ==
  /\ sw = "idle" /\ sweeps < MaxSweeps /\ status["R"] = "running"
  /\ ~Busy("R") /\ pre["R"] = 0 /\ status["C"] # "running" \* hasLiveDescendant
  /\ sw' = "final" /\ sweeps' = sweeps + 1
  /\ UNCHANGED <<conv, sb, gate, gby, rst, rby, stp, sby, report, killed, lost,
                 prompts, sends, restarts, stops, csusp, crashes>>

(* Final re-check; fixed, also descendants, and takes the gate. *)
SweepFinal ==
  /\ sw = "final"
  /\ IF status["R"] = "running" /\ ~Busy("R")
        /\ (Fixed("sandbox_gate") => status["C"] # "running" /\ gate = "none")
       THEN sw' = "stopping" /\ Take("suspend", None)
       ELSE sw' = "idle" /\ UNCHANGED <<gate, gby>>
  /\ UNCHANGED <<conv, sb, rst, rby, stp, sby, report, killed, lost, bounds>>

SuspendCycle ==
  /\ sw = "stopping"
  /\ Cycle({}) /\ sb' = "Suspended"
  /\ status' = [status EXCEPT !["R"] = "suspended"]
  /\ sw' = "idle"
  /\ IF gate = "suspend" THEN Release ELSE UNCHANGED <<gate, gby>>
  /\ UNCHANGED <<pre, q, busy, ran, stopAfter, rst, rby, stp, sby, report, lost, bounds>>

(* The sweep suspends an idle subagent: no sandbox change. *)
ChildSuspend ==
  /\ csusp < MaxChildSuspends /\ status["C"] = "running" /\ ~Busy("C")
  /\ pre["C"] = 0 /\ rp = "idle"
  /\ status' = [status EXCEPT !["C"] = "suspended"] /\ csusp' = csusp + 1
  /\ UNCHANGED <<pre, q, busy, ran, stopAfter, ops, report, killed, lost,
                 prompts, sends, restarts, stops, sweeps, crashes>>

------------------------------------------------------------------------------
(* Subagents *)

(* send_to_subagent from R's run: acked, prompt fire-and-forget. *)
Send ==
  /\ sends < MaxSends /\ busy["R"] /\ status["C"] = "running" /\ ~Finishing
  /\ pre' = [pre EXCEPT !["C"] = @ + 1] /\ sends' = sends + 1
  /\ UNCHANGED <<status, q, busy, ran, stopAfter, ops, report, killed, lost,
                 prompts, restarts, stops, sweeps, csusp, crashes>>

(* RUN_FINISHED or backstop: notify-once, then flush and read. *)
ReportTrigger ==
  /\ rp = "idle" /\ ~notified /\ ran /\ status["C"] = "running" /\ ~busy["C"]
  /\ notified' = TRUE /\ rp' = "read"
  /\ UNCHANGED <<conv, ops, published, notices, killed, lost, bounds>>

(* subagentIsBusy; fixed, accepted prompts count too. *)
ReportCheck ==
  /\ rp = "read"
  /\ LET childBusy == Busy("C") \/ (Fixed("finishing_gate") /\ pre["C"] > 0)
     IN IF childBusy THEN rp' = "idle" /\ notified' = FALSE
                     ELSE rp' = "publish" /\ UNCHANGED notified
  /\ UNCHANGED <<conv, ops, published, notices, killed, lost, bounds>>

(* bus.publish("subagent.finished"); fixed, with a dedupeKey. *)
ReportPublish ==
  /\ rp = "publish"
  /\ IF Fixed("notice_dedupe") /\ published
       THEN UNCHANGED notices ELSE notices' = notices + 1
  /\ published' = TRUE /\ rp' = "end"
  /\ UNCHANGED <<conv, ops, notified, killed, lost, bounds>>

(* sessions.end(C): stops its bridge and drops it. *)
ReportEnd ==
  /\ rp = "end"
  /\ lost' = (lost \/ pre["C"] > 0 \/ q["C"] > 0 \/ busy["C"])
  /\ status' = [status EXCEPT !["C"] = "ended"]
  /\ pre' = [pre EXCEPT !["C"] = 0] /\ q' = [q EXCEPT !["C"] = 0]
  /\ busy' = [busy EXCEPT !["C"] = FALSE]
  /\ rp' = "idle"
  /\ UNCHANGED <<ran, stopAfter, ops, notified, published, notices, killed, bounds>>

(* agent-host restarts: runs and notify-once set lost. *)
Crash ==
  /\ crashes < MaxCrashes
  /\ busy' = [c \in Convs |-> FALSE] /\ stopAfter' = None
  /\ gate' = "none" /\ gby' = None
  /\ rst' = "idle" /\ rby' = None /\ stp' = "idle" /\ sby' = None /\ sw' = "idle"
  /\ rp' = "idle" /\ notified' = FALSE /\ crashes' = crashes + 1
  /\ UNCHANGED <<status, pre, q, ran, sb, published, notices, killed, lost,
                 prompts, sends, restarts, stops, sweeps, csusp>>

------------------------------------------------------------------------------

Next ==
  \/ \E c \in Convs : \/ Prompt(c) \/ Enqueue(c) \/ StartRun(c) \/ RunDone(c)
                      \/ RestartBegin(c) \/ StopBegin(c)
  \/ RestartCycle \/ StopCycle
  \/ SweepCheck \/ SweepFinal \/ SuspendCycle \/ ChildSuspend
  \/ Send \/ ReportTrigger \/ ReportCheck \/ ReportPublish \/ ReportEnd
  \/ Crash

Spec == Init /\ [][Next]_vars

(* No restart or suspend cuts off another conversation's run. *)
NoKill == ~killed

(* A subagent with accepted or queued work is never ended. *)
NoLostWork == ~lost

(* The parent hears that its subagent finished at most once. *)
OneNotice == notices <= 1

=============================================================================
