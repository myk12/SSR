------------------------------ MODULE SynsusRound ------------------------------
(***************************************************************************)
(* Synsus's dataplane, one step a round, with the pipeline depth D.        *)
(*                                                                         *)
(* A step is round r: every active node sends its payload of r (a number   *)
(* of fragments, 0..F, to every peer; a receiver holds a prefix of them),  *)
(* then the control frames of r+1, which carry each node's row about       *)
(* ev = r+1-D and its sound set, then every active node's evaluation of ev *)
(* at r+1's deadline. Time is abstracted to "a frame arrived before its    *)
(* deadline or not"; that is the only place the synchrony assumption       *)
(* enters.                                                                 *)
(*                                                                         *)
(* THE PIPELINE. Round e's fragments may arrive until the boundary into    *)
(* e+D, e's row goes out in e+D's control frame and e is judged at e+D's   *)
(* deadline, i.e. in step e+D-1 (CFG_PIPE_DEPTH; the tracker counts a      *)
(* fragment into its own round's slot, the core judges cur - D). D = 1 is  *)
(* the round without a pipeline: ev = r. For D > 1 the D-1 rounds sent and  *)
(* not yet judged are held in fl: what each sender sent (s), what each     *)
(* receiver holds of it (h: fixed when the round is sent - a fragment that *)
(* is late past e+D is a lost one, and a frame on the wire stays there     *)
(* whatever its sender does later), and the receivers' sound sets when the *)
(* round's first fragments could land (Ss). The rx engine takes a fragment only *)
(* from a node in its sound set at arrival, and D evaluations (of e-D ..   *)
(* e-1) fall into e's arrival period, so a node dropped by any of them may *)
(* be counted partially (any prefix of what arrived); one dropped before   *)
(* e's first fragment counts 0. Steps run to K + D - 2, so that rounds     *)
(* 0..K-1 are all judged; rounds K.. carry no payload (never judged).      *)
(* The rounds before an activation and the restart of the judgement at E   *)
(* (quiet rounds E-D..E-1, judging from E+D) are modelled for D = 1 only:  *)
(* SynsusControl, the only spec that activates, assumes D = 1.             *)
(*                                                                         *)
(*   row       row_j[k] = what j holds of k's fragments of ev (a prefix:   *)
(*             FIFO links, a loss ends it), row_j[j] = what j sent. j      *)
(*             counts k only if k is in its sound set and in its run (the  *)
(*             run id fences other runs' frames); a node dropped while ev's*)
(*             fragments could still land may be counted partially         *)
(*             (for D = 1: at ev's own deadline).                          *)
(*   witness   k is a witness at j iff k's control frame arrived, k is in  *)
(*             S_j, k is in j's run, and (Variant):                        *)
(*               synsus     S_k = S_j and row_k|S_j = row_j|S_j  (Synsus)  *)
(*               mask_only  row_k|S_j = row_j|S_j  (negative control:      *)
(*                          without the sound-set equality)                *)
(*               no_mask    row_k = row_j  (ablation: the rows compared    *)
(*                          whole; the round agrees, the recovery rule     *)
(*                          does not - SynsusRecovery)                     *)
(*   decide    j commits ev iff j is in S_j and its witnesses with it are a*)
(*             quorum (N div 2 + 1 of the physical cluster, whatever the   *)
(*             membership); it commits row_j|S_j (row_j in no_mask) and S_j*)
(*             becomes the witness set. Otherwise j halts (fail-stop).     *)
(*   Ack       "frozen": the counts of e freeze at the boundary into e+D   *)
(*             and are what goes out, what is compared and what is         *)
(*             committed (synsus_presence_tracker: "all three must see one *)
(*             value"). "early" (negative control, D > 1): the row still   *)
(*             goes out in e+1's control frame and is compared there, as   *)
(*             without a pipeline, while the receiver keeps counting e's   *)
(*             fragments until e+D and commits the final count - the rx    *)
(*             window widened without moving the ack.                      *)
(*                                                                         *)
(* Faults, from a budget B for the whole behaviour: a lost (or late) frame *)
(* to one peer costs 1; a crash costs 1, and the crashing node's frames of *)
(* that step (its payload of r, its control frame of r+1) then reach any   *)
(* subset of its peers for free, before or after its own evaluation. A     *)
(* node halted at the previous step's evaluation (of r-D) may still have   *)
(* sent part of this round's payload: its fragments arrive at any subset,  *)
(* free.                                                                   *)
(*                                                                         *)
(* Activations (SynsusControl sets them, D = 1): a node with a pending     *)
(* activation sits round r out - no payload (the round before E is quiet), *)
(* no evaluation (the pipeline restarts at E), its control frames carry    *)
(* the new run id - and at the end of the step it runs the new run with    *)
(* the membership as its sound set.                                        *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS N,        \* nodes 0..N-1
          F,        \* fragments a node sends at most in a round
          K,        \* rounds judged in a behaviour (0..K-1)
          B,        \* fault budget
          FaultRounds, \* faults only in steps < FaultRounds (0: in every step)
          Variant,  \* "synsus", "mask_only" or "no_mask"
          D,        \* pipeline depth, 1..3 on the hardware (1: no pipeline)
          Ack       \* "frozen" (as built) or "early" (negative control)

ASSUME D \in Nat \ {0} /\ Ack \in {"frozen", "early"}

Nodes == 0..(N - 1)
Q == N \div 2 + 1
Frags == 0..F
NoAct == [rid |-> 0, M |-> {}]

VARIABLES
    r,          \* the step (round) the next step is
    budget,     \* faults left
    st,         \* st[i] \in {"act", "halt", "crash", "idle"}
    S,          \* sound set in force
    Sp,         \* the sound set before the last evaluation (for the partial count)
    haltAt,     \* round i halted at (the round it judged), -1
    commits,    \* commits[i]: set of <<round, vector, set compared under>> (the application's)
    rows,       \* rows[i]: set of <<round, row, set compared under>> of this incarnation's evaluations
    run,        \* the run id i's frames carry
    pend,       \* pending activation for the next step's end: [rid, M] or NoAct
    fl          \* the rounds in flight: fl[a] = round r - a, a = 1..D-1 (<<>> for D = 1)

rvars == <<r, budget, st, S, Sp, haltAt, commits, rows, run, pend, fl>>

ev == r + 1 - D     \* the round step r judges

(* A round in flight: s[k] fragments sent by k, h[<<k, j>>] of them held by*)
(* j, snap[<<k, j>>] held by the boundary into e+1 ("early" only; = h when *)
(* frozen), Ss[j] j's sound set before the first evaluation that can fall  *)
(* into e's arrival period.                                                *)
Rec(s, h, snap, ss) == [s |-> s, h |-> h, snap |-> snap, Ss |-> ss]
NoRec == Rec([k \in Nodes |-> 0], [p \in {} |-> 0], [p \in {} |-> 0], [i \in Nodes |-> Nodes])

Mask(row, set) == [k \in Nodes |-> IF k \in set THEN row[k] ELSE 0]
(* The subsets of X with at most n elements, built up instead of filtered  *)
(* out of SUBSET X (2^|X| each time: TLC's hot spot).                      *)
RECURSIVE AllSubsets(_, _)
AllSubsets(X, n) ==
    IF n <= 0 \/ X = {} THEN {{}}
    ELSE LET x == CHOOSE y \in X : TRUE
             Rest == AllSubsets(X \ {x}, n - 1)
         IN AllSubsets(X \ {x}, n) \cup {T \cup {x} : T \in Rest}

RInit ==
    /\ r = 0
    /\ budget = B
    /\ st = [i \in Nodes |-> "act"]
    /\ S = [i \in Nodes |-> Nodes]
    /\ Sp = [i \in Nodes |-> Nodes]
    /\ haltAt = [i \in Nodes |-> -1]
    /\ commits = [i \in Nodes |-> {}]
    /\ rows = [i \in Nodes |-> {}]
    /\ run = [i \in Nodes |-> 1]
    /\ pend = [i \in Nodes |-> NoAct]
    /\ fl = [a \in 1..(D - 1) |-> NoRec]

(* The nodes that take part in round r, and those whose payload of r may   *)
(* still be on the wire although they halted at the previous step's        *)
(* evaluation (of round r-D, at r's deadline).                             *)
Part == {i \in Nodes : st[i] = "act" /\ pend[i] = NoAct}
Late == {i \in Nodes : st[i] = "halt" /\ haltAt[i] = r - D}

(* j's row about the round of rec, from the counts cnt (rec.h or rec.snap) *)
(* and pc, the partial counts of nodes dropped while it could still land.  *)
Row(j, rec, cnt, pc) ==
    [k \in Nodes |->
        IF k = j THEN rec.s[j]
        ELSE IF run[k] # run[j] THEN 0
        ELSE IF <<k, j>> \in DOMAIN pc THEN pc[<<k, j>>]
        ELSE IF k \in S[j] /\ <<k, j>> \in DOMAIN cnt THEN cnt[<<k, j>>]
        ELSE 0]

Witness(k, j, rowk, rowj) ==
    /\ k \in S[j]
    /\ run[k] = run[j]
    /\ CASE Variant = "no_mask" -> rowk = rowj
         [] Variant = "mask_only" -> Mask(rowk, S[j]) = Mask(rowj, S[j])
         [] OTHER          -> S[k] = S[j] /\ Mask(rowk, S[j]) = Mask(rowj, S[j])

(* The evaluation of ev at the nodes Ev (P without those that crashed      *)
(* before it; none while ev < 0). ackOf: the rows compared, vecOf: the     *)
(* rows committed (the same unless Ack = "early").                         *)
Evaluate(P, crashed, Ev, ackOf, vecOf, got) ==
    LET W(j) == ({j} \cup {k \in P \ {j} : got[<<k, j>>] /\ Witness(k, j, ackOf[k], ackOf[j])}) \cap S[j]
        Commit(j) == j \in S[j] /\ Cardinality(W(j)) >= Q
        Vec(j) == IF Variant = "no_mask" THEN vecOf[j] ELSE Mask(vecOf[j], S[j])
        Act == {i \in Nodes : pend[i] # NoAct}   \* not in P: they sat the round out
    IN /\ st' = [i \in Nodes |->
                   IF i \in crashed THEN "crash"
                   ELSE IF i \in Act THEN "act"
                   ELSE IF i \in Ev THEN (IF Commit(i) THEN "act" ELSE "halt")
                   ELSE st[i]]
       /\ S' = [i \in Nodes |-> IF i \in Act THEN pend[i].M
                               ELSE IF i \in Ev /\ Commit(i) THEN W(i) ELSE S[i]]
       /\ Sp' = [i \in Nodes |-> IF i \in Act THEN pend[i].M ELSE IF i \in Ev THEN S[i] ELSE Sp[i]]
       /\ haltAt' = [i \in Nodes |-> IF i \in Act THEN -1
                                    ELSE IF i \in Ev /\ ~Commit(i) THEN ev ELSE haltAt[i]]
       /\ commits' = [i \in Nodes |-> IF i \in Ev /\ Commit(i)
                                     THEN commits[i] \cup {<<ev, Vec(i), S[i]>>} ELSE commits[i]]
       /\ rows' = [i \in Nodes |-> IF i \in Ev THEN rows[i] \cup {<<ev, ackOf[i], S[i]>>}
                                  ELSE IF i \in Act /\ st[i] # "act" THEN {} ELSE rows[i]]

(* The activations pending this step take effect at its end (round E =     *)
(* r + 1): Evaluate makes the activators active with the membership as     *)
(* their sound set; here their run id.                                     *)
Activate ==
    /\ run' = [i \in Nodes |-> IF pend[i] # NoAct THEN pend[i].rid ELSE run[i]]
    /\ pend' = [i \in Nodes |-> NoAct]

(* What a receiver may have counted by the boundary into e+1: any prefix   *)
(* of what it holds at e+D ("early" only).                                 *)
Snapshots(h) ==
    IF Ack = "early" /\ D > 1
    THEN {sn \in [DOMAIN h -> Frags] : \A p \in DOMAIN h : sn[p] <= h[p]}
    ELSE {h}

(* The choices of step r, enumerated as cheaply as TLC allows: the         *)
(* crashes first, then the free deliveries of crashed and late senders,    *)
(* then the costed losses up to what is left of the budget. The losses     *)
(* and free deliveries of round r's fragments are all of that round's      *)
(* arrivals (a fragment late past r+D is a lost one); the control frames   *)
(* are r+1's, the evaluation is of ev, from the round sent D-1 steps ago   *)
(* (this one for D = 1).                                                   *)
RoundStep ==
  /\ r < K + D - 1
  /\ LET P == Part
         Snd == P \cup Late
         Fr == IF r < K THEN Frags ELSE {0}
     IN
     LET usable == IF FaultRounds = 0 \/ r < FaultRounds THEN budget ELSE 0 IN
     \E s \in [Snd -> Fr] :
     \E crashed \in AllSubsets(P, usable) :
     \E before \in SUBSET crashed :
       LET free == crashed \cup Late
           FragPairs == {<<k, j>> \in Snd \X P : k # j /\ s[k] > 0}
           FreeFrag == {p \in FragPairs : p[1] \in free}
           CostFrag == FragPairs \ FreeFrag
           CtrlPairs == {<<k, j>> \in P \X P : k # j}
           FreeCtrl == {p \in CtrlPairs : p[1] \in crashed}
           CostCtrl == CtrlPairs \ FreeCtrl
           left == usable - Cardinality(crashed)
       IN
       \E hfree \in [FreeFrag -> Frags] :
       \E gfree \in [FreeCtrl -> BOOLEAN] :
       \E lostF \in AllSubsets(CostFrag, left) :
       \E lostC \in AllSubsets(CostCtrl, left - Cardinality(lostF)) :
       \E hlost \in [lostF -> Frags] :
         /\ \A p \in FreeFrag : hfree[p] <= s[p[1]]
         /\ \A p \in lostF : hlost[p] < s[p[1]]
         /\ LET h == [p \in FragPairs \cup {<<k, j>> \in Snd \X P : k # j} |->
                        IF p \in FreeFrag THEN hfree[p]
                        ELSE IF p \in lostF THEN hlost[p]
                        ELSE IF p \in FragPairs THEN s[p[1]] ELSE 0]
                got == [p \in CtrlPairs |-> IF p \in FreeCtrl THEN gfree[p] ELSE p \notin lostC]
            IN \E snap \in Snapshots(h) :
               LET cur == Rec(s, h, snap, Sp)
                   old == IF D = 1 THEN cur ELSE fl[D - 1]
                   Dropped == {<<k, j>> \in Nodes \X P : k # j /\ k \notin S[j] /\ k \in old.Ss[j]
                                                         /\ <<k, j>> \in DOMAIN old.snap
                                                         /\ old.snap[<<k, j>>] > 0}
               IN \E pc \in [Dropped -> Frags] :
                    /\ \A p \in Dropped : pc[p] <= old.snap[p]
                    /\ LET ackOf == [j \in P |-> Row(j, old, old.snap, pc)]
                           vecOf == [j \in P |-> Row(j, old, old.h, pc)]
                       IN Evaluate(P, crashed, IF ev >= 0 THEN P \ before ELSE {}, ackOf, vecOf, got)
                    /\ fl' = [a \in 1..(D - 1) |-> IF a = 1 THEN cur ELSE fl[a - 1]]
                    /\ budget' = budget - Cardinality(crashed) - Cardinality(lostF) - Cardinality(lostC)
  /\ r' = r + 1
  /\ Activate

(***************************************************************************)
(* AGREEMENT: every node that commits round rr commits the same vector,    *)
(* and in synsus under the same sound set.                                 *)
(***************************************************************************)
Agreement ==
    \A i, j \in Nodes : \A ci \in commits[i], cj \in commits[j] :
        ci[1] = cj[1] => /\ ci[2] = cj[2]
                         /\ (Variant = "synsus" => ci[3] = cj[3])

(***************************************************************************)
(* VACUITY: states the checks must reach (as invariants, these must be     *)
(* VIOLATED): every node commits round K-1; a row counts a node outside    *)
(* the set it was judged under (a partial count); a round judged while     *)
(* later rounds with payload are in flight. VacDroppedBefore(n) separates  *)
(* the depths: it HOLDS iff D <= n (tlc_all.sh runs both sides).           *)
(***************************************************************************)
VacAllCommitLast == ~\A i \in Nodes : \E c \in commits[i] : c[1] = K - 1
VacDroppedCounted == ~\E i \in Nodes : \E x \in rows[i] : \E k \in Nodes \ x[3] : x[2][k] > 0 /\ k # i
(* Counted in round e although dropped before the evaluation of e - n      *)
(* (rows of e - n record the set it was judged under): possible iff D > n. *)
VacDroppedBefore(n) ==
    ~\E i \in Nodes : \E x, y \in rows[i] : y[1] = x[1] - n /\ \E k \in Nodes \ ({i} \cup y[3]) : x[2][k] > 0
VacDeepDrop == VacDroppedBefore(1)     \* HOLDS for D = 1, violated for D >= 2
VacDeeperDrop == VacDroppedBefore(2)   \* HOLDS for D <= 2, violated for D = 3
VacInFlight == ~(ev >= 1 /\ \E a \in 1..(D - 1) : \E k \in DOMAIN fl[a].s : fl[a].s[k] > 0)

RSpec == RInit /\ [][RoundStep]_rvars
=============================================================================
