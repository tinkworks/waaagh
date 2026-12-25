---------------------------- MODULE DeviceClaims ----------------------------
(***************************************************************************)
(* skills/orchestrate/scripts/device-lock.sh: the locks behind the guard   *)
(* (#616 item 3). DeviceLock.tla models the guard itself with one lock     *)
(* file. Here the guard is one variable, g: at most one run is inside, as  *)
(* DeviceLock_flock.cfg shows, and a run's death frees it. The residuals   *)
(* of a mixed guard (DeviceLock_flock_mixed.cfg) are therefore not here.   *)
(*                                                                         *)
(* Files, in one repo:                                                     *)
(*   dl[d]    <path>.d/<d>.lock, the lock of one device (#563)             *)
(*   aside[d] <path>.d/<d>.lock.old.<pid>, WHO's earlier lock on d, which  *)
(*            a claim sets aside so that a failed claim can put it back    *)
(*   hf       <host path>, the whole-host claim (#626), with Split         *)
(*   path     <path>: "lock", a holder (an older copy's lock; without      *)
(*            Split also this copy's host claim); "marker", what older     *)
(*            copies read as a live holder while device locks are live;    *)
(*            "copy", the copy of the host claim (ok: it matches hf)       *)
(*                                                                         *)
(* One run of a current copy (an agent not in Old), all under the guard:   *)
(*   take_guard, sweep_old: a dead run's set-aside lock is put back while  *)
(*     its holder lives (RestoreAside), or just deleted (before #616's     *)
(*     third PR)                                                           *)
(*   claim --device S: refused beside another name's live host claim or    *)
(*     device lock; under WHO's own host claim it records S there. Else,   *)
(*     device by device: set aside WHO's own live lock (link, then rm),    *)
(*     or remove a stale one; link the new lock into place. When one       *)
(*     cannot be written, give_back undoes them all (all or none).         *)
(*   claim --host: refused beside another name's live host claim and any   *)
(*     live device lock (StackOwn: only another name's, before #629);      *)
(*     WHO's own live claim is replaced by a rename (HostRename), or by rm *)
(*     and link.                                                           *)
(*   record S: adds S to the host claim's list, or a lock for each new     *)
(*     device of a device claim, all or none.                              *)
(*   release (by name): removes the name's device locks, then its host one *)
(*   sync_marker (drop_guard, at the end of each): <path> gets the copy,   *)
(*     the marker or nothing; an out-of-date one is replaced by a rename   *)
(*     (StandInRename), or by rm and link. Without Marker: skipped.        *)
(* A caller has a claim only once its run ended normally ("claimed", exit  *)
(* 0). A release that has nothing to remove stands for every guarded run   *)
(* that only sweeps and syncs (status and check with a stale marker).      *)
(* One run of an older copy (Old, before #563): one lock, <path>, for the  *)
(*   whole host: refused while it reads as live and another's; else rm,    *)
(*   create. Its release removes it. It knows none of the other files.     *)
(*                                                                         *)
(* Agents run any number of these. Die kills an agent (its --pid) and its  *)
(* run; KillRun kills a current copy's run only (a timeout), and the agent *)
(* goes on with the claims it had been told of (an older copy killed so in *)
(* its own re-claim loses the lock: it cannot be fixed). Agents in Shared  *)
(* pass one --name under different PIDs. Judging is one step: under the guard no other run *)
(* changes a file, and a live holder can only become dead.                 *)
(* Not modelled: PID reuse, --stale-hours, --no-pid and partly written     *)
(* locks (DeviceLock.tla has them); a stand-in that cannot be written;     *)
(* several repos under one state root; check, which refuses when the lock  *)
(* is gone, so it can only narrow what is shown here; a set-aside file     *)
(* whose dead run's PID was reused: it is left while that process lives,   *)
(* the device reading as free; later it is put back only where no other    *)
(* name's lock and no host claim is live, and never once its holder        *)
(* released it or took the host (device-lock-killed.bats).                 *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,              \* number of agents
  Devs,           \* devices
  Old,            \* agents that run a copy from before #563
  Shared,         \* agents that pass the same --name
  Split,          \* the host claim has its own file (#626)
  Deaths,         \* agents may die
  Kills,          \* a run may be killed while its agent lives
  Marker,         \* sync_marker runs
  StackOwn,       \* a host claim ignores WHO's own live device locks (before #629)
  RestoreAside,   \* sweep_old puts a set-aside lock back
  HostRename,     \* WHO's own live host claim is replaced by a rename
  StandInRename   \* an out-of-date stand-in is replaced by a rename

Procs == 1..N
Host  == "host"
None  == [by |-> 0, new |-> FALSE]          \* no lock
Free  == [k |-> "none", by |-> 0, ok |-> FALSE]
Name(p) == IF p \in Shared THEN 0 ELSE p

VARIABLES
  g,        \* the agent whose run is inside the guard, or 0
  dl, aside, hf, path,
  alive,    \* per agent: its --pid lives
  pc, todo, \* per agent: where its run is; the devices left in the step's loop
  op,       \* per agent: "dev", "host", "rec" or "rel"
  want,     \* per agent: the devices its run asks for
  held,     \* ghost: what the agent was told it holds: devices, Host
  pre       \* ghost: dl when the run in the guard had swept

vars == <<g, dl, aside, hf, path, alive, pc, todo, op, want, held, pre>>

NoLocks == [d \in Devs |-> None]
Init == /\ g = 0 /\ dl = NoLocks /\ aside = NoLocks /\ hf = None /\ path = Free
        /\ alive = [p \in Procs |-> TRUE] /\ pc = [p \in Procs |-> "idle"]
        /\ todo = [p \in Procs |-> {}] /\ op = [p \in Procs |-> "rel"]
        /\ want = [p \in Procs |-> {}] /\ held = [p \in Procs |-> {}] /\ pre = NoLocks

Set(f, p, v) == [f EXCEPT ![p] = v]
Live(l)     == l.by # 0 /\ alive[l.by]
Mine(p, l)  == l.by # 0 /\ Name(l.by) = Name(p)
Theirs(p, l) == Live(l) /\ ~Mine(p, l)
Settled(l)  == [l EXCEPT !.new = FALSE]
AnyDev      == \E d \in Devs : Live(dl[d])
Files   == <<dl, aside, hf, path>>
Agent   == <<alive, op, want>>
Go(p, l, t) == pc' = Set(pc, p, l) /\ todo' = Set(todo, p, t)

\* <path> as read by this copy and by an older one.
PathHolder == IF path.k = "lock" THEN [by |-> path.by, new |-> FALSE] ELSE None
OldReadsLive == path.k = "marker" \/ (path.k \in {"lock", "copy"} /\ alive[path.by])
\* This copy's host claim: its own file, else (or an older copy's) <path>.
HostLocks == {hf, PathHolder}

\* ---- a run starts: the guard, then sweep_old ---------------------------------
Swept(d) == IF RestoreAside /\ Live(aside[d]) THEN aside[d] ELSE dl[d]
Start(p, o, S) ==
  /\ pc[p] = "idle" /\ alive[p] /\ g = 0 /\ g' = p
  /\ op' = Set(op, p, o) /\ want' = Set(want, p, S)
  /\ IF p \in Old THEN UNCHANGED <<dl, aside>>
     ELSE dl' = [d \in Devs |-> Swept(d)] /\ aside' = NoLocks
  /\ pre' = dl'
  \* A release gives up the name's claims before it runs.
  /\ held' = IF o = "rel" THEN [q \in Procs |-> IF Name(q) = Name(p) THEN {} ELSE held[q]] ELSE held
  /\ Go(p, IF p \in Old THEN "o_judge" ELSE IF o = "rel" THEN "r_dev" ELSE "judge",
        IF o = "rel" THEN Devs ELSE S)
  /\ UNCHANGED <<hf, path, alive>>

\* ---- claim and record ----------------------------------------------------------
\* host_record: the host claim's list changes, so its copy is out of date.
Recorded == path' = IF Split /\ path.k = "copy" THEN [path EXCEPT !.ok = FALSE] ELSE path
OwnHost(p) == \E l \in HostLocks : Live(l) /\ Mine(p, l)
Judge(p) ==
  /\ pc[p] = "judge" /\ UNCHANGED <<g, dl, aside, hf, held, pre>> /\ UNCHANGED Agent
  /\ IF \E l \in HostLocks : Theirs(p, l) THEN Go(p, "sync_no", {}) /\ UNCHANGED path
     ELSE IF op[p] = "host"
       THEN /\ Go(p, IF \E d \in Devs : IF StackOwn THEN Theirs(p, dl[d]) ELSE Live(dl[d])
                       THEN "sync_no" ELSE "h_rm", {})
            /\ UNCHANGED path
     ELSE IF OwnHost(p) THEN Go(p, "sync_rec", {}) /\ Recorded
     ELSE IF op[p] = "rec"
       \* The claim's token: a live lock of any other claim refuses, the same name's too.
       THEN /\ Go(p, IF ~(\E d \in Devs : Live(dl[d]) /\ dl[d].by = p)
                        \/ (\E d \in want[p] : Live(dl[d]) /\ dl[d].by # p) THEN "sync_no" ELSE "d_next",
                  {d \in want[p] : ~(Live(dl[d]) /\ dl[d].by = p)})
            /\ UNCHANGED path
     ELSE Go(p, IF \E d \in want[p] : Theirs(p, dl[d]) THEN "sync_no" ELSE "d_next", want[p]) /\ UNCHANGED path

\* take_device: WHO's own live lock is linked aside, then removed; a stale one is removed.
Pick(p) == CHOOSE d \in todo[p] : TRUE   \* the loop's order does not matter: Devs are symmetric
DNext(p) ==
  /\ pc[p] = "d_next" /\ UNCHANGED <<g, hf, path, held, pre>> /\ UNCHANGED Agent
  /\ IF todo[p] = {} THEN Go(p, "commit", Devs) /\ UNCHANGED <<dl, aside>>
     ELSE LET d == Pick(p) IN
       IF Live(dl[d]) THEN aside' = Set(aside, d, dl[d]) /\ UNCHANGED dl /\ Go(p, "d_rm", todo[p])
       ELSE dl' = Set(dl, d, None) /\ UNCHANGED aside /\ Go(p, "d_put", todo[p])
DRm(p) == /\ pc[p] = "d_rm" /\ dl' = Set(dl, Pick(p), None) /\ Go(p, "d_put", todo[p])
          /\ UNCHANGED <<g, aside, hf, path, held, pre>> /\ UNCHANGED Agent
\* put_lock: a temp file linked into place, or it cannot be written.
DPut(p) ==
  /\ pc[p] = "d_put" /\ UNCHANGED <<g, aside, hf, path, held, pre>> /\ UNCHANGED Agent
  /\ \/ dl' = Set(dl, Pick(p), [by |-> p, new |-> TRUE]) /\ Go(p, "d_next", todo[p] \ {Pick(p)})
     \/ UNCHANGED dl /\ Go(p, "undo_rm", Devs)
\* give_back, device by device: remove this run's lock, then link the one set aside back.
UndoRm(p) ==
  /\ pc[p] = "undo_rm" /\ UNCHANGED <<g, aside, hf, path, held, pre>> /\ UNCHANGED Agent
  /\ IF todo[p] = {} THEN Go(p, "sync_no", {}) /\ UNCHANGED dl
     ELSE LET d == Pick(p) IN /\ dl' = IF dl[d].new THEN Set(dl, d, None) ELSE dl
                              /\ Go(p, "undo_ln", todo[p])
UndoLn(p) ==
  /\ pc[p] = "undo_ln" /\ UNCHANGED <<g, hf, path, held, pre>> /\ UNCHANGED Agent
  /\ LET d == Pick(p) IN /\ dl' = IF aside[d] # None THEN Set(dl, d, aside[d]) ELSE dl
                         /\ aside' = Set(aside, d, None)
                         /\ Go(p, "undo_rm", todo[p] \ {d})
\* All taken: the set-aside locks go, one by one.
Commit(p) ==
  /\ pc[p] = "commit" /\ UNCHANGED <<g, dl, hf, path, held, pre>> /\ UNCHANGED Agent
  /\ IF todo[p] = {} THEN Go(p, "sync_yes", {}) /\ UNCHANGED aside
     ELSE aside' = Set(aside, Pick(p), None) /\ Go(p, "commit", todo[p] \ {Pick(p)})

\* The host lock goes in hf, or in <path>, where a stand-in is replaced too.
HostFile(l) == IF Split
  THEN hf' = l /\ path' = IF path.k = "copy" THEN [path EXCEPT !.ok = FALSE] ELSE path
  ELSE path' = (IF l = None THEN Free ELSE [k |-> "lock", by |-> l.by, ok |-> FALSE]) /\ UNCHANGED hf
HRm(p) ==
  /\ pc[p] = "h_rm" /\ UNCHANGED <<g, dl, aside, held, pre>> /\ UNCHANGED Agent
  /\ Go(p, "h_put", {})
  /\ IF HostRename /\ OwnHost(p) THEN UNCHANGED <<hf, path>> ELSE HostFile(None)
HPut(p) ==
  /\ pc[p] = "h_put" /\ UNCHANGED <<g, dl, aside, held, pre>> /\ UNCHANGED Agent
  /\ \/ HostFile([by |-> p, new |-> FALSE]) /\ Go(p, "sync_yes", {})
     \/ UNCHANGED <<hf, path>> /\ Go(p, "sync_no", {})

\* ---- release, by name ------------------------------------------------------------
RDev(p) ==
  /\ pc[p] = "r_dev" /\ UNCHANGED <<g, aside, hf, path, held, pre>> /\ UNCHANGED Agent
  /\ IF todo[p] = {} THEN Go(p, "r_host", {}) /\ UNCHANGED dl
     ELSE LET d == Pick(p) IN /\ dl' = IF Mine(p, dl[d]) THEN Set(dl, d, None) ELSE dl
                              /\ Go(p, "r_dev", todo[p] \ {d})
RHost(p) ==
  /\ pc[p] = "r_host" /\ UNCHANGED <<g, dl, aside, held, pre>> /\ UNCHANGED Agent
  /\ Go(p, "sync_yes", {})
  /\ hf' = IF Mine(p, hf) THEN None ELSE hf
  /\ path' = IF Mine(p, PathHolder) THEN Free
             ELSE IF path.k = "copy" /\ hf' # hf THEN [path EXCEPT !.ok = FALSE] ELSE path

\* ---- sync_marker, then the run ends -------------------------------------------------
WantKind == IF Live(hf) THEN "copy" ELSE IF AnyDev THEN "marker" ELSE "none"
InPlace == \/ path.k = "marker" /\ WantKind = "marker"
           \/ path.k = "copy" /\ WantKind = "copy" /\ path.ok
           \/ path.k = "lock" /\ (alive[path.by] \/ WantKind = "none")
           \/ path.k = "none" /\ WantKind = "none"
StandIn == CASE WantKind = "copy"   -> [k |-> "copy", by |-> hf.by, ok |-> TRUE]
             [] WantKind = "marker" -> [k |-> "marker", by |-> 0, ok |-> FALSE]
             [] OTHER               -> Free
SyncPc == {"sync_yes", "sync_no", "sync_rec"}
Sync(p) ==
  /\ pc[p] \in SyncPc /\ ~InPlace /\ Marker
  /\ path' = IF path.k = "none" \/ StandInRename THEN StandIn ELSE Free
  /\ UNCHANGED <<g, dl, aside, hf, pc, todo, held, pre>> /\ UNCHANGED Agent
Settle == dl' = [d \in Devs |-> Settled(dl[d])]
\* What a run that ends normally tells its caller; a claim moves a device from the same name's
\* earlier claim, whose token no longer has it.
Told(p) == LET S == IF op[p] = "host" THEN {Host} ELSE want[p] IN
  [q \in Procs |-> IF q = p THEN held[q] \cup S ELSE IF Name(q) = Name(p) THEN held[q] \ S ELSE held[q]]
End(p) ==
  /\ pc[p] \in SyncPc /\ (InPlace \/ ~Marker)
  /\ held' = IF pc[p] = "sync_yes" /\ op[p] # "rel" THEN Told(p) ELSE held
  /\ g' = 0 /\ Settle /\ pre' = NoLocks /\ Go(p, "idle", {})
  /\ op' = Set(op, p, "rel") /\ want' = Set(want, p, {})
  /\ UNCHANGED <<aside, hf, path, alive>>

\* ---- an older copy ----------------------------------------------------------------
OJudge(p) ==
  /\ pc[p] = "o_judge" /\ UNCHANGED <<g, dl, aside, hf, held, pre>> /\ UNCHANGED Agent
  /\ LET mine == path.k = "lock" /\ Mine(p, PathHolder) IN
     IF op[p] = "rel" THEN path' = (IF mine THEN Free ELSE path) /\ Go(p, "o_no", {})
     ELSE IF OldReadsLive /\ ~mine THEN UNCHANGED path /\ Go(p, "o_no", {})
     ELSE path' = Free /\ Go(p, "o_put", {})
OPut(p) ==
  /\ pc[p] = "o_put" /\ path' = [k |-> "lock", by |-> p, ok |-> FALSE] /\ Go(p, "o_yes", {})
  /\ UNCHANGED <<g, dl, aside, hf, held, pre>> /\ UNCHANGED Agent
OEnd(p) ==
  /\ pc[p] \in {"o_yes", "o_no"} /\ g' = 0 /\ pre' = NoLocks /\ Go(p, "idle", {})
  /\ held' = IF pc[p] = "o_yes" THEN Set(held, p, {Host}) ELSE held
  /\ op' = Set(op, p, "rel") /\ want' = Set(want, p, {})
  /\ UNCHANGED <<dl, aside, hf, path, alive>>

\* ---- the environment --------------------------------------------------------------
RunGone(p) == /\ g' = (IF g = p THEN 0 ELSE g) /\ (IF g = p THEN Settle ELSE UNCHANGED dl)
              /\ pre' = (IF g = p THEN NoLocks ELSE pre)
              /\ op' = Set(op, p, "rel") /\ want' = Set(want, p, {})
              /\ UNCHANGED <<aside, hf, path>>
Die(p) == /\ Deaths /\ alive[p] /\ alive' = Set(alive, p, FALSE) /\ held' = Set(held, p, {})
          /\ Go(p, "dead", {}) /\ RunGone(p)
KillRun(p) == /\ Kills /\ p \notin Old /\ g = p /\ Go(p, "idle", {}) /\ RunGone(p) /\ UNCHANGED <<alive, held>>

Begin(p) == \/ \E S \in (SUBSET Devs) \ {{}} : p \notin Old /\ (Start(p, "dev", S) \/ Start(p, "rec", S))
            \/ Start(p, "host", {}) \/ Start(p, "rel", {})
Step(p) == \/ Begin(p) \/ Judge(p) \/ DNext(p) \/ DRm(p) \/ DPut(p) \/ UndoRm(p) \/ UndoLn(p)
           \/ Commit(p) \/ HRm(p) \/ HPut(p) \/ RDev(p) \/ RHost(p) \/ Sync(p) \/ End(p)
           \/ OJudge(p) \/ OPut(p) \/ OEnd(p) \/ Die(p) \/ KillRun(p)
Next == \E p \in Procs : Step(p)
Spec == Init /\ [][Next]_vars

\* ---- properties --------------------------------------------------------------------
TypeOK == /\ g \in 0..N /\ path.k \in {"none", "lock", "marker", "copy"}
          /\ held \in [Procs -> SUBSET (Devs \cup {Host})]
          /\ \A p \in Procs : pc[p] \in {"idle", "dead"} \/ g = p
\* Two names never hold one device, nor one the host and the other anything.
Clash(A, B) == A \cap B # {} \/ (Host \in A /\ B # {}) \/ (Host \in B /\ A # {})
Exclusion == \A p, q \in Procs : Name(p) # Name(q) => ~Clash(held[p], held[q])
\* A live host claim of this copy and a live device lock never coexist (#616).
NoStacking == ~(AnyDev /\ (Live(hf) \/ (path.k = "lock" /\ path.by \notin Old /\ Live(PathHolder))))
\* With no run inside, a device lock an agent was told of has something in <path> that an
\* older copy reads as live.
MarkerUp == (g = 0 /\ Marker /\ \E p \in Procs : held[p] # {}) => OldReadsLive
\* A claim or record that failed leaves the device locks as it found them, except dead ones.
AllOrNone == \A p \in Procs : pc[p] = "sync_no" =>
  \A d \in Devs : aside[d] = None /\ (dl[d] = pre[d] \/ (dl[d] = None /\ ~Live(pre[d])))
\* What a live agent was told it holds has its lock, or its lock is set aside for the next sweep.
HeldLocked == \A p \in Procs : g = 0 =>
  /\ \A d \in held[p] \cap Devs : \/ dl[d].by = p \/ (RestoreAside /\ aside[d].by = p)
                                  \/ OwnHost(p)
  /\ Host \in held[p] => \E l \in HostLocks : l.by = p

Alias == [ pc |-> pc, op |-> op, want |-> want, guard |-> g, device_locks |-> dl,
           set_aside |-> aside, host_file |-> hf, path |-> path, alive |-> alive, held |-> held ]
=============================================================================
