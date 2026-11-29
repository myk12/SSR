----------------------------- MODULE SynsusRecovery ----------------------------
(***************************************************************************)
(* The recovery rule (synsusd.cpp decide(); the paper's Section 5)         *)
(* as an operator over a view - the nodes the control plane can            *)
(* ask - and its safety in every state of SynsusRound: stopping the cluster*)
(* at any moment and deciding from the reachable (not crashed) nodes never *)
(* ends the log before a committed round and never adopts a vector other   *)
(* than the committed one.                                                 *)
(*                                                                         *)
(* For the oldest round rr not committed by everyone in the view:          *)
(*   - someone in the view committed rr: adopt it;                         *)
(*   - else the candidates: rows about rr of the view, masked by their set,*)
(*     for which some X outside the view, in that set, has the largest     *)
(*     count of X among the view's rows. None: nobody committed rr, the    *)
(*     log ends before it. One vector: adopt it. Several: stay down.       *)
(*   Rule = "min", the per-node minimum of the rows, is a negative         *)
(*   control.                                                              *)
(***************************************************************************)
EXTENDS SynsusRound

CONSTANT Rule       \* "cand" or "min"

(* What the view holds about round rr. rowsOf(i) are i's (round, row, set) *)
(* triples - all its evaluations here; in SynsusControl only its halt record. *)
ViewCommitted(view, rr) == {c[2] : c \in UNION {{x \in commits[i] : x[1] = rr} : i \in view}}
ViewRows(view, rowsOf(_), rr) == {<<x[2], x[3]>> : x \in UNION {{y \in rowsOf(i) : y[1] = rr} : i \in view}}

MaxOf(X) == IF X = {} THEN 0 ELSE CHOOSE m \in X : \A y \in X : y <= m
MinOf(X) == CHOOSE m \in X : \A y \in X : m <= y

Cands(view, rowsOf(_), rr) ==
    LET R == ViewRows(view, rowsOf, rr)
        Mx(x) == MaxOf({p[1][x] : p \in R})
    IN {Mask(p[1], p[2]) : p \in {q \in R : \E x \in Nodes \ view : x \in q[2] /\ q[1][x] = Mx(x)}}

(* The outcome for round rr: [kind |-> "adopt", vec], [kind |-> "cut"] or  *)
(* [kind |-> "ambiguous"].                                                 *)
Outcome(view, rowsOf(_), rr) ==
    LET VC == ViewCommitted(view, rr)
        R == ViewRows(view, rowsOf, rr)
        C == Cands(view, rowsOf, rr)
    IN IF VC # {} THEN [kind |-> "adopt", vec |-> CHOOSE v \in VC : TRUE]
       ELSE IF Rule = "min"
            THEN IF R = {} THEN [kind |-> "cut", vec |-> <<>>]
                 ELSE [kind |-> "adopt", vec |-> [k \in Nodes |-> MinOf({p[1][k] : p \in R})]]
       ELSE IF Cardinality(C) > 1 THEN [kind |-> "ambiguous", vec |-> <<>>]
       ELSE IF C = {} THEN [kind |-> "cut", vec |-> <<>>]
       ELSE [kind |-> "adopt", vec |-> CHOOSE v \in C : TRUE]

AllCommitted(rr) == {c[2] : c \in UNION {{x \in commits[i] : x[1] = rr} : i \in Nodes}}

(* A decision for round rr contradicts nothing anyone committed.           *)
Consistent(o, rr) ==
    /\ o.kind = "cut" => AllCommitted(rr) = {}
    /\ o.kind = "adopt" => AllCommitted(rr) \subseteq {o.vec}

(***************************************************************************)
(* RECOVERY SAFETY: from the reachable nodes, with every evaluation's row, *)
(* the rounds in order until the first one that is cut or ambiguous.       *)
(***************************************************************************)
Reach == {i \in Nodes : st[i] # "crash"}
AllRows(i) == rows[i]

RecoverySafe ==
    Cardinality(Reach) >= Q =>
        \A rr \in 0..(r - 1) :
            (\A q \in 0..(rr - 1) : Outcome(Reach, AllRows, q).kind = "adopt")
                => Consistent(Outcome(Reach, AllRows, rr), rr)
=============================================================================
