---------------------------- MODULE SynsusPaxosInd -----------------------------
(***************************************************************************)
(* The control plane's agreement on decisions (SynsusControl's Prepare /   *)
(* Start / apply) for ANY number of attempts, runs and rounds, for a fixed *)
(* N: an inductive invariant for Apalache.                                 *)
(*                                                                         *)
(* Abstraction. A run id is a ballot. An attempt's decisions are a         *)
(* sequence of entries; what the rule decides is opaque here (its safety   *)
(* is SynsusRoundInd's RuleSafe): an attempt carries the decisions of the  *)
(* highest run its members accepted and may append new ones. So decisions  *)
(* are values ordered by extension, and agreement = any two applied        *)
(* decision sequences are prefixes of one another.                         *)
(*                                                                         *)
(*   Prepare  run b = the next run id (monotonic), to members M; any       *)
(*            subset takes it (promised := b, only if b is above what it   *)
(*            promised). If all of a majority M took it, b is proposed     *)
(*            with the highest-run accepted decisions among M, extended.   *)
(*            A bring-back (members include running nodes) is a special    *)
(*            case: nothing appended (synsusd's guard), so it is covered.  *)
(*   Accept   a node takes Start(b) only for the run it promised last and  *)
(*            above any run it ran (synsusd: run_id == promised, run < b); *)
(*            ghost votes records it.                                      *)
(*   Apply    an application applies b's decisions at its node's first     *)
(*            commit in b; a commit needs a quorum of witnesses running b  *)
(*            (run-id fencing), every one of which accepted Start(b): a    *)
(*            quorum of votes on b.                                        *)
(*                                                                         *)
(* Variant: "synsusd" (the control plane as implemented), "nopromise"      *)
(* (Start taken for any run above the node's last, the promise ignored:    *)
(* SynsusControl's nopromise), "eager" (applied when Start arrives:        *)
(* SynsusControl's eager). Both negative controls must fail.               *)
(*                                                                         *)
(* The invariant is Paxos' SafeAt, pairwise: for proposals c < b, b's      *)
(* decisions extend c's, or a majority can never vote on c (promised       *)
(* above it without having voted on it).                                   *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets, Apalache

CONSTANTS
    \* @type: Int;
    N,
    \* @type: Str;
    Variant

Nodes == 0..(N - 1)
Q == N \div 2 + 1
Vals == 0..2          \* what an appended entry can be (opaque)

VARIABLES
    \* @type: Int -> Int;
    promised,
    \* @type: Set({ node: Int, b: Int, es: Seq(Int) });
    votes,
    \* @type: Set({ b: Int, es: Seq(Int) });
    props,
    \* @type: Set({ b: Int, es: Seq(Int) });
    appl,
    \* @type: Int;
    nrun

vars == <<promised, votes, props, appl, nrun>>

\* @type: (Seq(Int), Seq(Int)) => Bool;
Prefix(a, c) == Len(a) <= Len(c) /\ SubSeq(c, 1, Len(a)) = a

\* @type: (Int, Int) => Bool;
Voted(i, b) == \E v \in votes : v.node = i /\ v.b = b

Init ==
    /\ promised = [i \in Nodes |-> 1]
    /\ votes = {}
    /\ props = {}
    /\ appl = {}
    /\ nrun = 2

Prepare ==
    \E M \in SUBSET Nodes, took \in SUBSET Nodes, x \in Vals, ext \in BOOLEAN :
      LET b == nrun
          T == {i \in took : promised[i] < b}
          Mv == {v \in votes : v.node \in M}
      IN /\ nrun' = nrun + 1
         /\ promised' = [i \in Nodes |-> IF i \in T THEN b ELSE promised[i]]
         /\ \/ /\ (T \cap M) = M /\ Cardinality(M) >= Q
               /\ \/ /\ Mv = {}
                     /\ props' = props \cup {[b |-> b, es |-> IF ext THEN <<x>> ELSE <<>>]}
                  \/ \E best \in Mv :
                       /\ \A v \in Mv : v.b <= best.b
                       /\ props' = props \cup {[b |-> b, es |-> IF ext THEN Append(best.es, x) ELSE best.es]}
            \/ props' = props
         /\ UNCHANGED <<votes, appl>>

Accept ==
    \E p \in props, i \in Nodes :
      /\ Variant = "nopromise" \/ promised[i] = p.b
      /\ \A v \in votes : v.node = i => v.b < p.b
      /\ votes' = votes \cup {[node |-> i, b |-> p.b, es |-> p.es]}
      /\ appl' = IF Variant = "eager" THEN appl \cup {p} ELSE appl
      /\ UNCHANGED <<promised, props, nrun>>

Apply ==
    \E p \in props, W \in SUBSET Nodes :
      /\ Cardinality(W) >= Q
      /\ \A i \in W : Voted(i, p.b)
      /\ appl' = appl \cup {p}
      /\ UNCHANGED <<promised, votes, props, nrun>>

Next == Prepare \/ Accept \/ Apply

(***************************************************************************)
(* THE INVARIANTS                                                          *)
(***************************************************************************)
Agreement == \A a1, a2 \in appl : Prefix(a1.es, a2.es) \/ Prefix(a2.es, a1.es)

\* @type: (Int) => Bool;
CannotVote(b) ==
    \E W \in SUBSET Nodes : Cardinality(W) >= Q /\ \A i \in W : promised[i] > b /\ ~Voted(i, b)

IndInv ==
    /\ nrun >= 2
    /\ \A i \in Nodes : promised[i] >= 1 /\ promised[i] < nrun
    \* proposals: one per run, below nrun
    /\ \A p \in props : 2 <= p.b /\ p.b < nrun
    /\ \A p1, p2 \in props : p1.b = p2.b => p1 = p2
    \* a vote is for a proposal, by a node that promised it (at least)
    /\ \A v \in votes : [b |-> v.b, es |-> v.es] \in props /\ promised[v.node] >= v.b /\ v.node \in Nodes
    /\ \A v1, v2 \in votes : v1.node = v2.node /\ v1.b = v2.b => v1 = v2
    \* applied: proposals with a quorum of votes
    /\ \A a \in appl : a \in props
    /\ \A a \in appl : \E W \in SUBSET Nodes : Cardinality(W) >= Q /\ \A i \in W : Voted(i, a.b)
    \* SafeAt, pairwise
    /\ \A c, p \in props : c.b < p.b => Prefix(c.es, p.es) \/ CannotVote(c.b)

(* The arbitrary states: at most 3 proposals, 2N votes, 2 applied          *)
(* decisions, decision sequences of 3 entries. Unlike SynsusRoundInd's, this *)
(* is a bound of the check (the invariant relates two proposals at a time, *)
(* so a small-model argument likely exists; it is not written out).        *)
IndInit ==
    /\ nrun = Gen(1)
    /\ promised = [i \in Nodes |-> Gen(1)]
    /\ votes = Gen(2 * N)
    /\ props = Gen(3)
    /\ appl = Gen(2)
    /\ \A p \in props : Len(p.es) <= 3
    /\ IndInv

(* VACUITY CHECKS: each must be VIOLATED from IndInit (ind.sh).            *)
NoTwoApplied == ~(\E a1, a2 \in appl : a1.b < a2.b /\ Len(a1.es) > 0)
NoUnsafePair == ~(\E c, p \in props : c.b < p.b /\ ~Prefix(c.es, p.es))
=============================================================================
