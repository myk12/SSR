---------------------------- MODULE SynsusRoundInd -----------------------------
(***************************************************************************)
(* Agreement of Synsus's round (SynsusRound) and safety of the recovery rule *)
(* (SynsusRecovery, synsusd decide()) for ANY number of rounds and ANY number of *)
(* faults, for a fixed N: inductive invariants, checked by Apalache from   *)
(* an arbitrary state (ind.sh).                                            *)
(*                                                                         *)
(* The round is SynsusRound's with the fault budget removed: any fragment  *)
(* prefix, any control frame lost, any crash (before or after the node's   *)
(* own evaluation), any partial count of a node dropped at the deadline,   *)
(* a halted node's late fragments anywhere; crashed nodes come back (core  *)
(* rebooted, synsusd's memory kept). One run (SynsusControl's fencing keeps runs *)
(* apart; within a run this is the whole argument).                        *)
(*                                                                         *)
(* Ghost records (never read by Next):                                     *)
(*   votes    every control frame sent: node, round, row, sound set - the  *)
(*            node's vote on the round (also one that crashed before its   *)
(*            own evaluation sent it);                                     *)
(*   commits  node, round, vector, the set compared under, the witnesses;  *)
(*   halts    the halt records synsusd keeps (node, round, row, set);      *)
(*   uninf    synsusd's uninformed rounds: the round after the last commit of *)
(*            a node that stopped with a commit as its last record. It     *)
(*            over-approximates the round voted on without a record (a     *)
(*            node that crashed right after committing r reports r + 1).   *)
(*                                                                         *)
(* IndRound (=> Agreement):                                                *)
(*   I1  a node votes at most once a round (one control frame, broadcast); *)
(*   I2  every commit has a quorum of witnesses that voted on its round    *)
(*       with its sound set and, masked by it, its vector;                 *)
(*   two commits of a round share a witness (quorum intersection), whose   *)
(*   one vote fixes both the set and the vector.                           *)
(* IndInv = IndRound and (=> RuleSafe, through the lemmas below):          *)
(*   C1  one commit / one halt record a node a round;                      *)
(*   H1  a halt record is the node's vote on that round;                   *)
(*   H2  a committer's own vote is its commit (and it is in its set);      *)
(*   H3  a node that voted on rr has a commit or a halt record of rr, or   *)
(*       rr is its uninformed round;                                       *)
(*   H4  an uninformed round has no record;                                *)
(*   H5  nobody holds more of k's fragments of a round than k counts       *)
(*       itself (prefixes of what k sent).                                 *)
(*                                                                         *)
(* WHY A SMALL ARBITRARY STATE IS ENOUGH. Every conjunct is universal, or  *)
(* existential only over records of the SAME round (I2's witness votes,    *)
(* H1-H3's matching record); every pair a conjunct relates is of one       *)
(* round; Next never reads a ghost record. So removing all records but one *)
(* round's from a state keeps IndInv, and a step from the smaller state    *)
(* adds the same records. A counterexample to any obligation - an          *)
(* invariant's violation, or IndInv' failing after a step (the failing     *)
(* instance is about one round: the step's own, which has no old records,  *)
(* or an older one, which the step does not touch) - therefore shrinks to  *)
(* one round's records, and by I1 and C1 a node has at most one vote,      *)
(* commit and halt record there. IndInit (Gens) builds exactly those       *)
(* states, so the check is complete for any number of rounds and records.  *)
(* A commits-are-a-prefix invariant (a node that runs commits every round, *)
(* so a cut round is followed by no commit) would chain rounds and break   *)
(* this; it is left to TLC (SynsusRecovery) and to the step itself.        *)
(*                                                                         *)
(* ENCODING. F = 1 (a node sends 0 or 1 fragment a round): a row or a      *)
(* vector is the set of nodes counted 1; records hold no functions, and    *)
(* in the arbitrary states every member of a set of nodes is a constant    *)
(* node (only membership is symbolic). Generated sets (Gen) have symbolic  *)
(* members, bound every nested set by Gen's argument (with Gen(2) a 3-node *)
(* vector could not exist: IndInit had no commits and every obligation     *)
(* held vacuously), and made N = 5 time out. Quorums are a constant (see   *)
(* QUORUMS), the round's rows, witnesses and committers are bound by       *)
(* equations rather than LET (inlined at every use). F >= 2 is left to TLC *)
(* (bounded).                                                              *)
(*                                                                         *)
(* THE PIPELINE (SynsusRound's D). With depth D the round                  *)
(* judged at a step was sent D - 1 steps earlier, and D evaluations fall   *)
(* into its arrival period. AnyD makes the step cover every D at once:     *)
(* the fragments held of the judged round are any subset of its senders    *)
(* (who may since have halted or crashed), a node outside the receiver's   *)
(* sound set may be counted partially whenever it was dropped, and a       *)
(* node may crash at a boundary without a vote (Quiet: the D - 1 steps     *)
(* of a run before its first judgement; allowed at any boundary). The      *)
(* votes, records and uninformed rounds are unchanged: a node votes on X   *)
(* once, in X+D's control frame, and judges X at X+D's deadline, so the    *)
(* judged round plays the part r plays without a pipeline. What the        *)
(* proof uses of a row is only H5 (nobody counts more of k than k sent),   *)
(* which every D keeps.                                                    *)
(*                                                                         *)
(* PROOF STRUCTURE (ind.sh): IndInv is inductive (Init => IndInv, IndInv   *)
(* /\ Next => IndInv', one query per conjunct); Agreement follows from     *)
(* IndRound's conjuncts (through L0); RuleSafe through the lemmas L1-L3,   *)
(* each checked from the conjuncts of IndInv and earlier lemmas it needs   *)
(* (fewer hypotheses: the same or a stronger result, much smaller          *)
(* queries). Vacuity checks (must be VIOLATED from IndInit) show the       *)
(* arbitrary states hold what the obligations are about.                   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, Apalache

CONSTANTS
    \* @type: Int;
    N,
    \* every set of exactly Q nodes, written out in the MC module (QuorumsOK)
    \* @type: Set(Set(Int));
    Quorums,
    \* TRUE: the rule leaves out the nodes uninformed about the round (synsusd);
    \* FALSE: the negative control MCRoundIndNoInf
    \* @type: Bool;
    UninfRule,
    \* TRUE: the round of ANY pipeline depth D (see THE PIPELINE); FALSE:
    \* the round without a pipeline, as SynsusRound with D = 1
    \* @type: Bool;
    AnyD

Nodes == 0..(N - 1)
Q == N \div 2 + 1

(* QUORUMS. "At least Q nodes" is stated as "contains a member of the      *)
(* constant set Quorums" (QuorumsOK: exactly the sets of Q nodes). Then    *)
(* that two quorums meet is a fact about constants; as a count over the    *)
(* symbolic members of a generated set it is a pigeonhole problem, which   *)
(* at N = 5 the solver did not answer in 840 s.                            *)
QuorumsOK == Quorums = {T \in SUBSET Nodes : Cardinality(T) = Q}
\* @type: (Set(Int)) => Bool;
HasQuorum(X) == \E T \in Quorums : T \subseteq X

(* a row or a vector: the set of nodes counted 1; a count read back        *)
\* @type: (Set(Int), Int) => Int;
Dig(row, k) == IF k \in row THEN 1 ELSE 0
\* @type: (Set(Int), Int) => Bool;
In(m, k) == k \in m
(* equality of two sets of nodes, as membership (the solver's cost: an     *)
(* equality of generated sets is far slower)                               *)
\* @type: (Set(Int), Set(Int)) => Bool;
SetEq(a, b) == \A k \in Nodes : k \in a <=> k \in b

(* a row masked by a set is the vector; two masked rows are equal          *)
\* @type: (Set(Int), Set(Int), Set(Int)) => Bool;
MEqV(row, set, vec) == \A k \in Nodes : Dig(vec, k) = IF In(set, k) THEN Dig(row, k) ELSE 0
\* @type: (Set(Int), Set(Int), Set(Int), Set(Int)) => Bool;
MEq(r1, s1, r2, s2) == \A k \in Nodes : (IF In(s1, k) THEN Dig(r1, k) ELSE 0) = (IF In(s2, k) THEN Dig(r2, k) ELSE 0)

VARIABLES
    \* @type: Int;
    r,
    \* @type: Int -> Str;
    st,
    \* @type: Int -> Set(Int);
    S,
    \* @type: Int -> Set(Int);
    Sp,
    \* @type: Int -> Int;
    haltAt,
    \* @type: Set({ node: Int, rnd: Int, vec: Set(Int), set: Set(Int), wit: Set(Int) });
    commits,
    \* @type: Set({ node: Int, rnd: Int, row: Set(Int), set: Set(Int) });
    votes,
    \* @type: Set({ node: Int, rnd: Int, row: Set(Int), set: Set(Int) });
    halts,
    \* @type: Set({ node: Int, rnd: Int });
    uninf

vars == <<r, st, S, Sp, haltAt, commits, votes, halts, uninf>>

Init ==
    /\ r = 0
    /\ st = [i \in Nodes |-> "act"]
    /\ S = [i \in Nodes |-> Nodes]
    /\ Sp = [i \in Nodes |-> Nodes]
    /\ haltAt = [i \in Nodes |-> -1]
    /\ commits = {}
    /\ votes = {}
    /\ halts = {}
    /\ uninf = {}

Round ==
    LET P == {i \in Nodes : st[i] = "act"}
        Late == {i \in Nodes : st[i] = "halt" /\ haltAt[i] = r - 1}
        Snd == P \cup Late
        Ev(before) == P \ before
        Dropped(k, j) == k \notin S[j] /\ (AnyD \/ k \in Sp[j])
    IN
    \* F = 1: Sent = the nodes that sent their fragment; H[j] = whose fragment
    \* j holds (any loss); PC[j] = the part counted for a node dropped at the
    \* deadline; G[j] = whose control frame j got. Row, W and Cm are the rows,
    \* witness sets and committers, bound by equations instead of LET
    \* definitions: Apalache inlines a LET definition at every use, and at
    \* N = 5 the nested inlining (Cm -> W -> Wit -> row) ran out of memory.
    \E Sent \in SUBSET Nodes, crashed \in SUBSET P, before \in SUBSET P,
       H, PC, G, Row, W \in [Nodes -> SUBSET Nodes], Cm \in SUBSET Nodes :
      /\ before \subseteq crashed
      /\ \A j \in Nodes : H[j] \subseteq (IF AnyD THEN Sent ELSE Sent \cap Snd) /\ PC[j] \subseteq H[j]
      \* row_j[l] = 1: j's own fragment sent, or l's fragment held and counted
      /\ Row = [j \in Nodes |-> {l \in Nodes : IF l = j THEN l \in Sent
                                              ELSE IF Dropped(l, j) THEN l \in PC[j]
                                              ELSE l \in S[j] /\ l \in H[j]}]
      \* the witnesses of j (with j): same set, rows equal under it
      /\ W = [j \in Nodes |-> {k \in S[j] : k = j \/
                                (k \in P /\ k \in G[j] /\ S[k] = S[j] /\ Row[k] \cap S[j] = Row[j] \cap S[j])}]
      /\ Cm = {i \in Ev(before) : i \in S[i] /\ HasQuorum(W[i])}   \* = Cardinality(W[i]) >= Q
      /\ LET Hl == Ev(before) \ Cm IN
         /\ st' = [i \in Nodes |-> IF i \in crashed THEN "crash"
                                  ELSE IF i \in Cm THEN "act" ELSE IF i \in Hl THEN "halt" ELSE st[i]]
         /\ S' = [i \in Nodes |-> IF i \in Cm THEN W[i] ELSE S[i]]
         /\ Sp' = [i \in Nodes |-> IF i \in Ev(before) THEN S[i] ELSE Sp[i]]
         /\ haltAt' = [i \in Nodes |-> IF i \in Hl THEN r ELSE haltAt[i]]
         /\ commits' = commits \cup {[node |-> i, rnd |-> r, vec |-> Row[i] \cap S[i],
                                      set |-> S[i], wit |-> W[i]] : i \in Cm}
         \* every node of P sent its control frame about r (it may have
         \* reached nobody: G)
         /\ votes' = votes \cup {[node |-> k, rnd |-> r, row |-> Row[k], set |-> S[k]] : k \in P}
         /\ halts' = halts \cup {[node |-> i, rnd |-> r, row |-> Row[i], set |-> S[i]] : i \in Hl}
         \* synsusd's uninformed round of a node that stopped with a commit as
         \* its last record: crashed before evaluating r (voted on r): r;
         \* crashed right after committing r (no vote on r + 1): r + 1
         /\ uninf' = uninf \cup {[node |-> i, rnd |-> r] : i \in before}
                           \cup {[node |-> i, rnd |-> r + 1] : i \in crashed \cap Cm}
      /\ r' = r + 1

(* A crashed node comes back: its core rebooted, synsusd's memory kept.    *)
Return ==
    \E i \in Nodes :
      /\ st[i] = "crash"
      /\ st' = [st EXCEPT ![i] = "idle"]
      /\ S' = [S EXCEPT ![i] = {}]
      /\ Sp' = [Sp EXCEPT ![i] = {}]
      /\ UNCHANGED <<r, haltAt, commits, votes, halts, uninf>>

(* AnyD: nodes crash at a boundary without voting (a run's first D - 1     *)
(* steps judge nothing; over-approximated: at any boundary).               *)
Quiet ==
    /\ AnyD
    /\ \E crashed \in SUBSET Nodes :
         /\ \A i \in crashed : st[i] = "act"
         /\ st' = [i \in Nodes |-> IF i \in crashed THEN "crash" ELSE st[i]]
    /\ UNCHANGED <<r, S, Sp, haltAt, commits, votes, halts, uninf>>

Next == Round \/ Return \/ Quiet

(***************************************************************************)
(* THE INVARIANTS                                                          *)
(***************************************************************************)
Agreement ==
    \A c1, c2 \in commits : c1.rnd = c2.rnd => SetEq(c1.vec, c2.vec) /\ SetEq(c1.set, c2.set)
(* the commits of node X against those of node Y: the MC modules conjoin   *)
(* it over every ordered pair (AgreementSplit), one query each             *)
\* @type: (Int, Int) => Bool;
AgreementAt(X, Y) ==
    \A c1, c2 \in commits : c1.node = X /\ c2.node = Y /\ c1.rnd = c2.rnd =>
        SetEq(c1.vec, c2.vec) /\ SetEq(c1.set, c2.set)

TypeOK ==
    /\ r >= 0
    /\ \A i \in Nodes : st[i] \in {"act", "halt", "crash", "idle"}
    /\ \A i \in Nodes : S[i] \subseteq Nodes /\ Sp[i] \subseteq Nodes
    /\ \A i \in Nodes : haltAt[i] >= -1 /\ haltAt[i] < r
    /\ \A c \in commits : c.node \in Nodes /\ c.vec \subseteq Nodes /\ c.set \subseteq Nodes /\ c.wit \subseteq Nodes
    /\ \A v \in votes : v.node \in Nodes /\ v.row \subseteq Nodes /\ v.set \subseteq Nodes
    /\ \A x \in halts : x.node \in Nodes /\ x.row \subseteq Nodes /\ x.set \subseteq Nodes
    /\ \A u \in uninf : u.node \in Nodes

Bnd ==   \* records are about past rounds (an uninformed round: up to now)
    /\ \A v \in votes : 0 <= v.rnd /\ v.rnd < r
    /\ \A c \in commits : 0 <= c.rnd /\ c.rnd < r
    /\ \A x \in halts : 0 <= x.rnd /\ x.rnd < r
    /\ \A u \in uninf : 0 <= u.rnd /\ u.rnd <= r /\ st[u.node] \in {"crash", "idle"}
I1 == \A v1, v2 \in votes : v1.node = v2.node /\ v1.rnd = v2.rnd => SetEq(v1.row, v2.row) /\ SetEq(v1.set, v2.set)
I2q == \A c \in commits : HasQuorum(c.wit)
I2w == \A c \in commits : \A w \in c.wit :
         \E v \in votes : v.node = w /\ v.rnd = c.rnd /\ SetEq(v.set, c.set) /\ MEqV(v.row, c.set, c.vec)
I2 == I2q /\ I2w
C1 == /\ \A c1, c2 \in commits : c1.node = c2.node /\ c1.rnd = c2.rnd =>
            SetEq(c1.vec, c2.vec) /\ SetEq(c1.set, c2.set) /\ SetEq(c1.wit, c2.wit)
      /\ \A x1, x2 \in halts : x1.node = x2.node /\ x1.rnd = x2.rnd => SetEq(x1.row, x2.row) /\ SetEq(x1.set, x2.set)
H1 == \A x \in halts : \E v \in votes : v.node = x.node /\ v.rnd = x.rnd /\ SetEq(v.row, x.row) /\ SetEq(v.set, x.set)
H2 == \A c \in commits :
         /\ c.node \in c.set
         /\ \E v \in votes : v.node = c.node /\ v.rnd = c.rnd /\ SetEq(v.set, c.set) /\ MEqV(v.row, c.set, c.vec)
H3 == \A v \in votes :
         \/ \E c \in commits : c.node = v.node /\ c.rnd = v.rnd
         \/ \E x \in halts : x.node = v.node /\ x.rnd = v.rnd
         \/ [node |-> v.node, rnd |-> v.rnd] \in uninf
H4 == \A u \in uninf :
         /\ \A c \in commits : c.node = u.node => c.rnd # u.rnd
         /\ \A x \in halts : x.node = u.node => x.rnd # u.rnd
H5 == \A v1, v2 \in votes : v1.rnd = v2.rnd => Dig(v1.row, v2.node) <= Dig(v2.row, v2.node)

IndRound == TypeOK /\ Bnd /\ I1 /\ I2
IndInv == IndRound /\ C1 /\ H1 /\ H2 /\ H3 /\ H4 /\ H5

(***************************************************************************)
(* THE RULE, for one round rr and a view M (SynsusRecovery's Outcome, synsusd *)
(* decide()), written with quantifiers instead of sets of vectors:         *)
(*   Mi = M minus the nodes uninformed about rr; fewer than Q: stay down;  *)
(*   a commit of rr in M: adopt it;                                        *)
(*   else the candidates: halt records of rr in Mi whose set holds some x  *)
(*   outside Mi and whose count of x is the largest among Mi's records;    *)
(*   none: cut; all one vector: adopt it; two different: stay down.        *)
(* The view is any set of nodes, crashed ones included (synsusd's memory   *)
(* outlives the core): more than the control plane can ask.                *)
(***************************************************************************)
\* @type: (Set(Int), Int, Int) => Bool;
Informed(M, rr, i) == i \in M /\ (UninfRule => [node |-> i, rnd |-> rr] \notin uninf)

\* @type: (Set(Int), Int, { node: Int, rnd: Int, row: Set(Int), set: Set(Int) }) => Bool;
IsCand(M, rr, p) ==
    /\ Informed(M, rr, p.node) /\ p.rnd = rr
    /\ \E x \in Nodes :
         /\ ~Informed(M, rr, x) /\ In(p.set, x)
         /\ \A q \in halts : Informed(M, rr, q.node) /\ q.rnd = rr => Dig(q.row, x) <= Dig(p.row, x)

\* @type: (Set(Int), Int) => Bool;
InView(M, rr) == \E d \in commits : d.node \in M /\ d.rnd = rr
\* @type: (Set(Int), Int) => Bool;
Speaks(M, rr) == \E T \in Quorums : \A t \in T : Informed(M, rr, t)

(* RULE SAFETY: from any view, a committed round is adopted with its vector*)
(* or not decided at all (never cut, never another vector). The proof as   *)
(* lemmas, for a view M and the commits of a                               *)
(* node X; the MC modules conjoin each over every view of at least Q nodes *)
(* and every node (a smaller view stays down), so that Apalache checks the *)
(* conjuncts as separate queries.                                          *)

(* L0 (pigeonhole): two commits share a witness (for Agreement).           *)
WitMeet == \A c1, c2 \in commits : \E w \in c1.wit : w \in c2.wit

(* L1 (pigeonhole): a view that speaks about a committed round holds an    *)
(* informed witness of the commit.                                         *)
\* @type: (Set(Int), Int) => Bool;
QuorumMeetAt(M, X) ==
    \A c \in commits : c.node = X /\ Speaks(M, c.rnd) =>
        \E w \in c.wit : Informed(M, c.rnd, w)

(* L2: with nothing of the round committed in the view, that witness has   *)
(* a halt record of the round: its vote (H3, H1, I1), so the commit's set  *)
(* and, masked, its vector (I2).                                           *)
\* @type: (Set(Int), Int) => Bool;
WitnessHaltAt(M, X) ==
    \A c \in commits : c.node = X /\ Speaks(M, c.rnd) /\ ~InView(M, c.rnd) =>
        \E p \in halts : /\ Informed(M, c.rnd, p.node) /\ p.rnd = c.rnd
                        /\ SetEq(p.set, c.set) /\ MEqV(p.row, c.set, c.vec)

(* L2a: an informed witness of a commit, with nothing of the round         *)
(* committed in the view, has a halt record of the round equal to its      *)
(* vote (H3: not a commit - it would be in the view -, not uninformed;     *)
(* H1, I1: the record is the vote; I2: the vote is the commit's). L2 is    *)
(* L1 and L2a together.                                                    *)
\* @type: (Set(Int), Int) => Bool;
WitHaltAt(M, X) ==
    \A c \in commits : c.node = X /\ ~InView(M, c.rnd) =>
        \A w \in c.wit : Informed(M, c.rnd, w) =>
            \E p \in halts : p.node = w /\ p.rnd = c.rnd /\ SetEq(p.set, c.set) /\ MEqV(p.row, c.set, c.vec)

(* L3: that halt record is a candidate: the committer is outside the view  *)
(* (or the view would hold its commit), in the set (H2), and nobody holds  *)
(* more of its fragments than it counts itself (H5, H1).                   *)
\* @type: (Set(Int), Int) => Bool;
CandOfCommitAt(M, X) ==
    \A c \in commits : c.node = X /\ Speaks(M, c.rnd) /\ ~InView(M, c.rnd) =>
        \E p \in halts : IsCand(M, c.rnd, p) /\ MEqV(p.row, p.set, c.vec)

(* RuleSafe: a commit in the view is c's (Agreement); else a candidate is  *)
(* c's vector (L3), so every candidate is, or two differ.                  *)
\* @type: (Set(Int), Int) => Bool;
RuleSafeAt(M, X) ==
    \A c \in commits : c.node = X =>
        LET rr == c.rnd IN
        \/ ~Speaks(M, rr)                                          \* stays down
        \/ /\ InView(M, rr)                                        \* adopts the view's commit
           /\ \A d \in commits : d.node \in M /\ d.rnd = rr => SetEq(d.vec, c.vec)
        \/ /\ ~InView(M, rr)
           /\ \E p \in halts : IsCand(M, rr, p)                    \* not a cut
           \* every candidate is c's vector, or two differ (stays down)
           /\ \A p \in halts : IsCand(M, rr, p) =>
                \/ MEqV(p.row, p.set, c.vec)
                \/ \E q \in halts : IsCand(M, rr, q) /\ ~MEq(p.row, p.set, q.row, q.set)

(* over the views of at least Q nodes: a smaller one has fewer than Q      *)
(* informed nodes (they are a subset of it) and stays down by definition.  *)
Maj == {M \in SUBSET Nodes : Cardinality(M) >= Q}
QuorumMeet == \A M \in Maj : \A X \in Nodes : QuorumMeetAt(M, X)
WitHalt == \A M \in Maj : \A X \in Nodes : WitHaltAt(M, X)
WitnessHalt == \A M \in Maj : \A X \in Nodes : WitnessHaltAt(M, X)
CandOfCommit == \A M \in Maj : \A X \in Nodes : CandOfCommitAt(M, X)
RuleSafe == \A M \in Maj : \A X \in Nodes : RuleSafeAt(M, X)

(***************************************************************************)
(* THE ARBITRARY STATES (see "why a small arbitrary state is enough")      *)
(***************************************************************************)
(* By the shrinking argument a counterexample keeps the records of one     *)
(* round, and by I1 and C1 (conjuncts of IndInv) at most one vote, commit  *)
(* and halt record a node there. So the arbitrary states are: any r, any   *)
(* st, S, Sp; haltAt r - 1 or "other" (Next and the invariants only ask    *)
(* whether it is r - 1); one round rho for all ghost records, any set of   *)
(* nodes holding a record of each kind, and any sets of nodes in them.     *)
(* Every member of a set is then a constant node and only membership is    *)
(* symbolic: with generated sets (symbolic members) the solver did not     *)
(* answer N = 5 Agreement in 30 min under any SMT encoding.                *)
\* @type: Set(Int);
RhoGen == Gen(1)
Gens ==
    /\ r = Gen(1)
    /\ \E ST \in [Nodes -> {"act", "halt", "crash", "idle"}], SS, SP \in [Nodes -> SUBSET Nodes],
          HA \in [Nodes -> BOOLEAN] :
         /\ st = ST /\ S = SS /\ Sp = SP
         /\ haltAt = [i \in Nodes |-> IF HA[i] THEN r - 1 ELSE -1]
    /\ \E rho \in RhoGen, VOT, COM, HAL, UNI \in SUBSET Nodes,
          VR, VS, CV, CS, CW, HR, HS \in [Nodes -> SUBSET Nodes] :
         /\ votes = {[node |-> i, rnd |-> rho, row |-> VR[i], set |-> VS[i]] : i \in VOT}
         /\ commits = {[node |-> i, rnd |-> rho, vec |-> CV[i], set |-> CS[i], wit |-> CW[i]] : i \in COM}
         /\ halts = {[node |-> i, rnd |-> rho, row |-> HR[i], set |-> HS[i]] : i \in HAL}
         /\ uninf = {[node |-> i, rnd |-> rho] : i \in UNI}

IndInit == Gens /\ IndInv
(* The hypotheses of each lemma: conjuncts of IndInv and earlier lemmas,   *)
(* only those the lemma's proof uses (fewer hypotheses, the same or a      *)
(* stronger result; TypeOK, not needed here, made them 10x slower).        *)
L0Init == Gens /\ I2q
AgrInit == Gens /\ I1 /\ I2w /\ WitMeet
L1Init == Gens /\ I2q
L2aInit == Gens /\ I1 /\ I2w /\ H1 /\ H3
L2Init == Gens                      \* L1, L2a at (M, X): in the conjunct
L3Init == Gens /\ H1 /\ H2 /\ H5     \* L2 at (M, X): in the conjunct
RSInit == Gens /\ Agreement          \* L3 at (M, X): in the conjunct

(* VACUITY CHECKS: each must be VIOLATED from the IndInit it is run from   *)
(* (ind.sh): the arbitrary states do contain what the obligations are      *)
(* about.                                                                  *)
NoTwoCommits == ~(\E c1, c2 \in commits : c1.node # c2.node /\ c1.rnd = c2.rnd)
NoUninfVoterOfCommit ==
    ~(\E v \in votes, c \in commits : [node |-> v.node, rnd |-> v.rnd] \in uninf /\ c.rnd = v.rnd)
NoHaltBesideCommit == ~(\E c \in commits, x \in halts : c.rnd = x.rnd /\ c.node # x.node)
(* PIPELINE CHECK, one Round step from IndInit (ind.sh: `--next=Round      *)
(* --length=1`, the step's state only; by Bnd the votes of round r - 1     *)
(* after it are the step's): no vote cast in the step counts a node that   *)
(* has come back (idle). It must HOLD without AnyD (a judged round's       *)
(* fragments come from the round's own senders, which are active or just   *)
(* halted) and be VIOLATED with AnyD (sent D - 1 steps ago, the sender     *)
(* since crashed and back): the relaxation is in force.                    *)
NoReturnedSender == \A v \in votes : v.rnd = r - 1 => \A l \in v.row : l = v.node \/ st[l] # "idle"
NoCandidateCase ==
    ~(\E M \in SUBSET Nodes, c \in commits :
        Speaks(M, c.rnd) /\ ~InView(M, c.rnd) /\ \E p \in halts : IsCand(M, c.rnd, p))
=============================================================================
