------------------------------- MODULE SynsusLog -------------------------------
(***************************************************************************)
(* What Synsus is to its applications: one log, a slot a round, each slot  *)
(* decided at most once - a vector of committed counts, or a gap (nothing  *)
(* was or ever will be committed in it) - and never changed after.         *)
(* SynsusControl refines it (MCRefine: the mapping), whatever the faults, the *)
(* control plane's retries, its interleaved coordinators and the nodes     *)
(* that come back.                                                         *)
(***************************************************************************)
CONSTANTS Rounds, Vals, Blank     \* Blank: a value of Vals' type, for slots without one

(* a slot: one record type, so that TLC can compare and fingerprint them   *)
Undecided == [kind |-> "undecided", v |-> Blank]
Gap == [kind |-> "gap", v |-> Blank]
Val(x) == [kind |-> "val", v |-> x]

VARIABLE log

LInit == log = [rr \in Rounds |-> Undecided]

(* Some undecided slots become decided; a decided slot never changes.      *)
LNext ==
    /\ log' \in [Rounds -> {Val(x) : x \in Vals} \cup {Gap, Undecided}]
    /\ \A rr \in Rounds : log[rr] # Undecided => log'[rr] = log[rr]

LSpec == LInit /\ [][LNext]_log
=============================================================================
