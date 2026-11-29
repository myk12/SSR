----------------------------- MODULE SynsusControl -----------------------------
(***************************************************************************)
(* The control plane (synsusd.cpp's coordinator) on top                    *)
(* of SynsusRound: what synsusd does between rounds, with every outcome of its *)
(* RPCs, interleaved with the rounds and with other attempts.              *)
(*                                                                         *)
(*   Return(i)  a crashed node comes back: its core rebooted (rows gone),  *)
(*              synsusd's memory intact. Its uninformed round: the round it*)
(*              may have voted on without a record (its control frame      *)
(*              about u leaves before its own evaluation of u) - the round *)
(*              after its last commit, or its activation's E-1 + 1; none   *)
(*              if its last record is a halt.                              *)
(*   Prepare    one attempt of a coordinator. If some node runs: a         *)
(*              bring-back, members = the lowest running node's sound set  *)
(*              (prepared live) plus any non-running nodes outside it      *)
(*              (rebooted). Otherwise a restart from any majority view of  *)
(*              the non-running nodes. Each Prepare may be lost; a node    *)
(*              takes it only for a run id above every one it took (the    *)
(*              promise); a live Prepare only on a running node. If every  *)
(*              member took it, the attempt is pending with its decisions: *)
(*              from the replies - the highest run's accepted decisions    *)
(*              carried, the rule for the rounds after them.               *)
(*              A bring-back decides nothing new (synsusd refuses it).     *)
(*   Start      of any pending attempt, at any later boundary (another     *)
(*              coordinator may have prepared in between): to any subset   *)
(*              of its members; a node takes it only for the run it        *)
(*              promised last (not in nopromise), keeps the decisions,     *)
(*              activates at E = r + 1 (SynsusRound's pend: the round      *)
(*              before E is quiet).                                        *)
(*   Round      SynsusRound's step, plus: the halt record kept by synsusd; at a *)
(*              node's first commit in the run that carried decisions, its *)
(*              application applies them (eager: at Start).                *)
(*                                                                         *)
(* CP selects the control plane; all but synsusd are ablations, negative   *)
(* controls that must fail:                                                *)
(*   synsusd    the control plane as implemented                           *)
(*   eager      decisions applied when Start arrives, not at the first     *)
(*              commit of the run                                          *)
(*   nopromise  Start taken for any run above the node's, the promise      *)
(*              ignored                                                    *)
(*   noinf      without the uninformed round                               *)
(* (eager and nopromise leave the uninformed round out as well.)           *)
(***************************************************************************)
EXTENDS SynsusRound, Sequences

(* The activation's timing (E = r + 1, one quiet round, the uninformed     *)
(* round as the round after the last commit) is the one without a          *)
(* pipeline; the round model's D > 1 is checked without activations.       *)
ASSUME D = 1

CONSTANTS R,        \* coordinator attempts (Prepares) in a behaviour
          CP,       \* the control plane, see above
          Returns   \* TRUE: crashed nodes may come back

VARIABLES
    hrec,       \* the halt record the control plane reads: [rnd, row, S] or NoHalt
    dec,        \* decisions accepted with a Start: [rid, entries, through, done] or NoDec
    applied,    \* the application's applied decisions: a sequence of entries
    promised,   \* the highest run id taken in a Prepare
    staged,     \* the last Prepare's [rid, M] the node took
    actAt,      \* E of the node's last activation
    uninf,      \* the uninformed round, -1
    rbudget,    \* Prepares left
    nrun,       \* the next run id
    pending     \* attempts every member took the Prepare of: [rid, members, live, entries]

cvars == <<hrec, dec, applied, promised, staged, actAt, uninf, rbudget, nrun, pending>>
vars == <<rvars, cvars>>

Zero == [k \in Nodes |-> 0]
NoHalt == [rnd |-> -1, row |-> Zero, S |-> {}]
NoDec == [rid |-> 0, entries |-> <<>>, through |-> -1, done |-> TRUE]

(* An entry: a round adopted (vec under S) or cut (the log ends before rnd,*)
(* rounds rnd .. E-1 are empty; E filled in at Start).                     *)
Adopt(rr, v, s) == [rnd |-> rr, vec |-> v, S |-> s, cut |-> FALSE, E |-> -1]
Cut(rr) == [rnd |-> rr, vec |-> Zero, S |-> {}, cut |-> TRUE, E |-> -1]
WithEnd(es, E) == [k \in 1..Len(es) |-> IF es[k].cut /\ es[k].E = -1 THEN [es[k] EXCEPT !.E = E] ELSE es[k]]

MaxI(X, d) == IF X = {} THEN d ELSE CHOOSE m \in X : \A y \in X : y <= m
MinNode(X) == CHOOSE m \in X : \A y \in X : m <= y
LastCommit(i) == MaxI({c[1] : c \in commits[i]}, -1)
RowAt(set, rr) == (CHOOSE x \in set : x[1] = rr)[2]

Init ==
    /\ RInit
    /\ hrec = [i \in Nodes |-> NoHalt]
    /\ dec = [i \in Nodes |-> NoDec]
    /\ applied = [i \in Nodes |-> <<>>]
    /\ promised = [i \in Nodes |-> 1]
    /\ staged = [i \in Nodes |-> NoAct]
    /\ actAt = [i \in Nodes |-> 0]
    /\ uninf = [i \in Nodes |-> -1]
    /\ rbudget = R
    /\ nrun = 2
    /\ pending = {}

(***************************************************************************)
(* THE DECISION (synsusd decide()).                                        *)
(***************************************************************************)
HrecView(i) == hrec[i]

RECURSIVE DecideRounds(_, _, _, _)
DecideRounds(view, rr, hi, acc) ==
    IF rr > hi THEN [ok |-> TRUE, entries |-> acc]
    ELSE LET M == {i \in view : ~(CP = "synsusd" /\ uninf[i] = rr)}
             Hr == {i \in M : HrecView(i).rnd = rr}
             Rws == {<<HrecView(i).row, HrecView(i).S>> : i \in Hr}
             Mx(x) == MaxI({p[1][x] : p \in Rws}, 0)
             Cs == {p \in Rws : \E x \in Nodes \ M : x \in p[2] /\ p[1][x] = Mx(x)}
             Vs == {Mask(p[1], p[2]) : p \in Cs}
         IN IF Cardinality(M) < Q \/ Cardinality(Vs) > 1 THEN [ok |-> FALSE, entries |-> acc]
            ELSE IF Vs = {} THEN [ok |-> TRUE, entries |-> Append(acc, Cut(rr))]
            ELSE LET p == CHOOSE q \in Cs : TRUE
                 IN DecideRounds(view, rr + 1, hi, Append(acc, Adopt(rr, Mask(p[1], p[2]), p[2])))

Decide(view) ==
    LET decs == {dec[i] : i \in view} \ {NoDec}
        best == IF decs # {} THEN CHOOSE d \in decs : \A e \in decs : e.rid <= d.rid ELSE NoDec
        lo == MaxI({LastCommit(i) : i \in view} \cup {best.through}, -1)
        hi == MaxI({HrecView(i).rnd : i \in view} \cup {LastCommit(i) : i \in view}
                   \cup (IF CP = "synsusd" THEN {uninf[i] : i \in view} ELSE {}), -1)
        res == DecideRounds(view, lo + 1, hi, <<>>)
    IN [ok |-> res.ok, entries |-> best.entries \o res.entries, new |-> Len(res.entries)]

(***************************************************************************)
(* THE ACTIONS                                                             *)
(***************************************************************************)
Alive == {i \in Nodes : st[i] # "crash"}
Running == {i \in Alive : st[i] = "act"}

Return(i) ==
    /\ Returns /\ r < K /\ st[i] = "crash"
    /\ LET lc == LastCommit(i)
           h == hrec[i].rnd
       IN uninf' = [uninf EXCEPT ![i] = IF h > lc /\ h >= actAt[i] THEN -1 ELSE MaxI({lc, actAt[i] - 1}, -1) + 1]
    /\ st' = [st EXCEPT ![i] = "idle"]
    /\ S' = [S EXCEPT ![i] = {}]
    /\ Sp' = [Sp EXCEPT ![i] = {}]
    /\ haltAt' = [haltAt EXCEPT ![i] = -1]
    /\ rows' = [rows EXCEPT ![i] = {}]
    /\ UNCHANGED <<r, budget, commits, run, pend, fl, hrec, dec, applied, promised, staged, actAt, rbudget, nrun, pending>>

(* Prepare(rid) to members (live: prepared without a reboot), every outcome. *)
PrepareTo(members, live, rid) ==
    \E got \in SUBSET members :
      LET took == {i \in got : st[i] # "crash" /\ rid > promised[i] /\ (i \in live => st[i] = "act")}
          boot == took \ live
          d == Decide(members)
          ok == /\ took = members
                /\ d.ok
                /\ ~(live # {} /\ d.new > 0)     \* the bring-back guard
      IN /\ promised' = [i \in Nodes |-> IF i \in took THEN rid ELSE promised[i]]
         /\ staged' = [i \in Nodes |-> IF i \in took THEN [rid |-> rid, M |-> members] ELSE staged[i]]
         /\ st' = [i \in Nodes |-> IF i \in boot THEN "idle" ELSE st[i]]
         /\ S' = [i \in Nodes |-> IF i \in boot THEN {} ELSE S[i]]
         /\ Sp' = [i \in Nodes |-> IF i \in boot THEN {} ELSE Sp[i]]
         /\ haltAt' = [i \in Nodes |-> IF i \in boot THEN -1 ELSE haltAt[i]]
         /\ rows' = [i \in Nodes |-> IF i \in boot THEN {} ELSE rows[i]]
         /\ UNCHANGED hrec
         /\ pending' = IF ok THEN pending \cup {[rid |-> rid, members |-> members, entries |-> d.entries]}
                       ELSE pending

Prepare ==
    /\ r < K /\ rbudget > 0
    /\ rbudget' = rbudget - 1
    /\ nrun' = nrun + 1
    /\ \/ /\ Running # {}
          /\ LET c == MinNode(Running)
                 Out == {i \in Alive \ Running : i \notin S[c]}
             IN \E J \in SUBSET Out :
                  /\ J # {}
                  /\ PrepareTo(S[c] \cup J, S[c], nrun)
                  /\ UNCHANGED applied
       \/ \E view \in SUBSET (Alive \ Running) :
            /\ Cardinality(view) >= Q
            /\ PrepareTo(view, {}, nrun)
            /\ UNCHANGED applied
    /\ UNCHANGED <<r, budget, commits, run, pend, fl, dec, actAt, uninf>>

Start ==
    /\ r < K
    /\ \E att \in pending : \E got \in SUBSET att.members :
         LET es == WithEnd(att.entries, r + 1)
             takes(i) == /\ st[i] \notin {"crash", "halt"}
                         /\ promised[i] = att.rid \/ CP = "nopromise"
                         /\ run[i] < att.rid
             acc == {i \in got : takes(i)}
         IN /\ pend' = [i \in Nodes |-> IF i \in acc
                                         THEN [rid |-> att.rid, M |-> att.members]
                                         ELSE pend[i]]
            /\ dec' = [i \in Nodes |-> IF i \in acc
                                        THEN [rid |-> att.rid, entries |-> es, through |-> r, done |-> CP = "eager"]
                                        ELSE dec[i]]
            /\ applied' = [i \in Nodes |-> IF i \in acc /\ CP = "eager" THEN applied[i] \o es ELSE applied[i]]
            /\ pending' = pending \ {att}
    /\ UNCHANGED <<r, budget, st, S, Sp, haltAt, commits, rows, run, fl, hrec, promised, staged, actAt, uninf, rbudget, nrun>>

Round ==
    /\ RoundStep
    /\ hrec' = [i \in Nodes |-> IF haltAt'[i] = r /\ haltAt[i] # r
                                THEN [rnd |-> r, row |-> RowAt(rows'[i], r), S |-> S[i]] ELSE hrec[i]]
    /\ LET committed(i) == \E c \in commits'[i] : c[1] = r
           now(i) == committed(i) /\ dec[i] # NoDec /\ dec[i].rid = run[i] /\ ~dec[i].done
       IN /\ applied' = [i \in Nodes |-> IF now(i) THEN applied[i] \o dec[i].entries ELSE applied[i]]
          /\ dec' = [i \in Nodes |-> IF now(i) THEN [dec[i] EXCEPT !.done = TRUE] ELSE dec[i]]
          /\ uninf' = [i \in Nodes |-> IF committed(i) THEN -1 ELSE uninf[i]]
    /\ actAt' = [i \in Nodes |-> IF pend[i] # NoAct THEN r + 1 ELSE actAt[i]]
    /\ UNCHANGED <<promised, staged, rbudget, nrun, pending>>

Next == Round \/ Prepare \/ Start \/ \E i \in Nodes : Return(i)
Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* DECISION AGREEMENT: what any application holds for a round - committed  *)
(* by its node or applied from a decision - is one vector; a cut before rr *)
(* leaves rr .. E-1 empty everywhere.                                      *)
(***************************************************************************)
Entries(i) == {applied[i][k] : k \in 1..Len(applied[i])}
Held(rr) == {c[2] : c \in UNION {{x \in commits[i] : x[1] = rr} : i \in Nodes}}
            \cup {e.vec : e \in UNION {{x \in Entries(i) : ~x.cut /\ x.rnd = rr} : i \in Nodes}}

DecisionAgreement ==
    /\ \A rr \in 0..K : Cardinality(Held(rr)) <= 1
    /\ \A i \in Nodes : \A e \in Entries(i) : e.cut => \A rr \in e.rnd..(e.E - 1) : Held(rr) = {}
=============================================================================
