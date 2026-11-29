# Synsus's agreement and recovery in TLA+

Two kinds of check of the same three layers - the dataplane's round, the
recovery rule and the control plane:

- **A, TLC (explicit state, bounded)**: the three layers as specs,
  model-checked over every behaviour of a small cluster (N = 3, a few rounds,
  a few faults, one or two coordinator attempts), with ablations as negative
  controls, and a refinement mapping to the log Synsus offers its applications.
- **B, Apalache (symbolic, inductive)**: for each layer an inductive invariant,
  checked for **any number of rounds, faults, runs and attempts** at a fixed N
  (N = 3 and N = 5), for the round also for **any pipeline depth D**. What is
  left bounded is N and, for the round, F = 1 (a node sends 0 or 1 fragment a
  round). For the round and the rule the size of the arbitrary state is not a
  bound (see "Why a small arbitrary state is enough"); for the Paxos layer it
  is: at most 3 proposals, 2N votes and decision sequences of 3 entries in the
  state the step starts from (the invariant relates two proposals at a time,
  so a similar argument likely holds, but it is not written out).

What is proven where, and what is not, is in "How the pieces fit".

## The specs

| file | what |
|---|---|
| `SynsusRound.tla` | the dataplane, one step a round: payload prefixes, control frames with the row and the sound set, the evaluation, crashes before or after the own evaluation, a halted node's late fragments, activations with the quiet round, the pipeline depth `D` (round e judged in step e+D-1, the rounds in flight in `fl`). Fault budget B, `FaultRounds`. Invariant `Agreement`. `Variant` = `"synsus"` (the protocol) or one of two ablations, `Ack = "early"` a third. |
| `SynsusRecovery.tla` | the recovery rule (synsusd's `decide()`) as an operator over a view; `RecoverySafe`: deciding from the non-crashed nodes in any state never cuts a committed round nor adopts another vector. `Rule = "min"` (the per-node minimum of the rows) is a negative control. |
| `SynsusControl.tla` | the control plane on top of SynsusRound: crashed nodes coming back with synsusd's memory (the uninformed round), Prepare (bring-back or restart, every lost reply, promises), Start (any subset, at any later boundary, interleaved with other attempts), applying decisions at the first commit of the run. `CP = "synsusd"` or one of three ablations. Invariant `DecisionAgreement`. |
| `SynsusLog.tla` | the abstract log: a slot a round, decided once (a vector or a gap), never changed. |
| `MCRefine.tla` | SynsusControl refines SynsusLog (a slot = what any application holds for that round). |
| `SynsusRoundInd.tla` | B for the round and the rule: unbounded faults, crashed nodes coming back, ghost records (votes, commits, halt records, synsusd's uninformed rounds). `IndRound` (I1, I2) gives `Agreement`; `IndInv` adds C1, H1-H5 and gives `RuleSafe` through the lemmas L0-L3, one step each. `AnyD`: the round of every pipeline depth at once. |
| `SynsusPaxosInd.tla` | B for the control plane's agreement on decisions: run ids as ballots, decisions as sequences ordered by extension, Paxos' SafeAt pairwise as the invariant. Variants `nopromise`, `eager` = SynsusControl's. |
| `MC*.tla`, `*.cfg` | model wrappers (TLC cfgs; Apalache's typed instances, written by `gen_mc.py N [pipe]`). |
| `tlc_all.sh [REGEX]` | every TLC row below, with its expected outcome; `logs/NAME.{cfg,log}`. |
| `ind.sh MODEL` | the Apalache obligations of one model and its vacuity checks (`MCRoundInd`, `MCRoundInd5`, `MCRoundIndPipe`, `MCRoundIndPipe5`, `MCRoundIndNoInf`, `MCPaxosInd`, `MCPaxosInd5`, `MCPaxosIndNoPromise`, `MCPaxosIndEager`). |
| `run.sh MODEL` | TLC on one model (`CFG=`, `TLC_WORKERS=`, `TLC_HEAP=`). |

### The variants

The protocol and its ablations. Every ablation is a negative control: it must
be violated, which shows that the checks reach the behaviours the protocol's
rules are there for.

| layer | value | what | expected |
|---|---|---|---|
| round | `Variant = "synsus"` | k is a witness at j iff S_k = S_j and the rows agree masked by S_j; j commits its row masked by S_j | Agreement, RecoverySafe |
| round | `Variant = "mask_only"` | the rows compared masked, without S_k = S_j | Agreement violated |
| round | `Variant = "no_mask"` | the rows compared whole, the whole row committed | Agreement holds, RecoverySafe violated |
| round | `Ack = "early"` (D > 1) | the row about e goes out in e+1's control frame while e's fragments still count until e+D | Agreement violated |
| rule | `Rule = "min"` | the per-node minimum of the rows instead of the candidates | RecoverySafe violated |
| control plane | `CP = "synsusd"` | the control plane as implemented | DecisionAgreement, refinement |
| control plane | `CP = "eager"` | decisions applied when Start arrives, not at the first commit of the run | violated |
| control plane | `CP = "nopromise"` | Start taken for any run above the node's, the promise ignored | violated (needs K >= 5) |
| control plane | `CP = "noinf"` | the rule without the uninformed round | violated |

(`eager` and `nopromise` also leave the uninformed round out.)

## Tools

JDK 21, `tla2tools.jar` 1.8.0 and Apalache 0.62.3, found under `$TLA_HOME`
(default `~/opt/tla`: `jdk/`, `tla2tools.jar`, `apalache/`). Apalache's
bundled Z3 needs glibc 2.34; on an older system, build Z3 4.14.1 from source
and replace the `libz3.so` / `libz3java.so` inside `apalache.jar`.
`TLC_META` and `APALACHE_WORK` move the two tools' working directories
(default `/tmp/$USER-tlc`, `/tmp/$USER-apalache`).

## How an inductive check works

For an invariant `IndInv` Apalache checks `Init => IndInv`
(`--init=Init --length=0`), `IndInv /\ Next => IndInv'` (`--init=IndInit
--length=1`, where `IndInit` builds an *arbitrary* state and assumes
`IndInv`) and `IndInv => Property` (`--length=0` from `IndInit`). Together
they prove `Property` in every reachable state of every length. What the
models rely on:

1. **Vacuity checks.** An obligation from an arbitrary state holds trivially
   if that state cannot contain what the obligation is about. Every model
   therefore carries vacuity checks, properties like "there are no two
   commits of one round" that must be *violated* from `IndInit`; `ind.sh`
   reports them next to the obligations.
2. **Why a small arbitrary state is enough.** Every conjunct of `IndInv` is
   universal, or existential only over records of the same round; every pair
   a conjunct relates is of one round; `Next` never reads a ghost record. So
   a counterexample to any obligation shrinks to one round's records, and by
   I1 and C1 a node has at most one vote, commit and halt record there.
   `IndInit` therefore builds exactly that: one symbolic round for all ghost
   records, any set of nodes holding a record of each kind, any sets of nodes
   inside them (and haltAt as r - 1 or "other", all `Next` asks). This is
   not a bound on the proof. (A commits-are-a-prefix invariant would chain
   rounds and break the argument; it is TLC's, see below.)
3. **Constant members.** With F = 1 a row is the set of nodes counted 1; in
   the arbitrary state every member of a set of nodes is a constant node and
   only membership is symbolic. Likewise "at least Q nodes" is "contains a
   member of `Quorums`", a constant written out in the MC module
   (`QuorumsOK` checks it is every set of Q nodes), so that two quorums meet
   is a fact about constants instead of a pigeonhole problem for the solver.
4. **Lemmas with only the hypotheses they use.** `RuleSafe` is a chain of
   lemmas, each checked from the conjuncts its proof uses (fewer hypotheses:
   the same or a stronger result, and queries of seconds). Agreement and every
   lemma are split into one query per node pair or per view and node; from L2
   on a query is the step at its own (M, X): the earlier lemmas at (M, X) -
   proven for every (M, X) - imply this one.
5. **The step's size.** Apalache inlines a LET definition at every use, so the
   rows, witness sets and committers of the round are bound by equations (one
   copy each), and `--discard-disabled=false` skips the separate "is the step
   enabled" query.
6. **Seeds.** Z3's time on such queries can be heavy-tailed; `ind.sh` restarts
   a query with another random seed after 120, 120, 300, 300, 900, ... s.

## How the pieces fit

1. **Agreement within a run** (`SynsusRoundInd`, `IndRound`): any number of
   rounds and faults (lost frames, crashes before or after the own
   evaluation, partial counts at a drop, late fragments of a halted node),
   with or without the pipeline, at any depth (`AnyD`; TLC: D = 1..3).
2. **The rule is safe** (`SynsusRoundInd`, `IndInv`, `RuleSafe`, also with
   `AnyD`): in any state of a run, from any view (any set of nodes, crashed
   ones included), for any committed round the rule adopts the committed
   vector or decides nothing; it never cuts a committed round. With synsusd's
   uninformed round, which over-approximates the round a node may have voted
   on without a record. That a cut is also safe for the rounds after it needs
   "a node's commits are a prefix" (a running node evaluates every round),
   which TLC checks (`RecoverySafe`, the rounds in order) and the round's step
   shows.
3. **Decisions agree across attempts** (`SynsusPaxosInd`): any number of
   Prepares, lost replies, interleaved coordinators and Starts; a decision
   applied by one application is a prefix of, or extends, any other applied
   one. The rule's output is opaque there; what 2 proves is what is carried.
4. **The composition** - 1 to 3 with run-id fencing, the quiet round before
   an activation, the decision range (`lo` / `hi`), nodes coming back,
   applying at the first commit - is checked by TLC on `SynsusControl` and by
   the refinement to `SynsusLog`, at the bounds of the table, not inductively.

Not modelled: time (a frame is before its deadline or not: the synchrony
assumption), the payload contents (counts only), synsusd's liveness (an
attempt may always fail), the loss of synsusd's state file (such a node sits
out, which only removes it from views), activations under a pipeline (the
quiet rounds E-D..E-1 and judging from E+D: `SynsusControl` assumes D = 1).

## The pipeline in the model

The dataplane may pipeline the round (`CFG_PIPE_DEPTH` = D, 1..3): round e's
fragments may arrive until the boundary into e+D, e's row goes out in e+D's
control frame, and the core judges e at e+D's deadline. D = 1 is the round
without a pipeline. `SynsusRound` carries D as a constant (TLC, D = 1..3),
`SynsusRoundInd` covers every D at once (Apalache, `AnyD`).

- **A step** t is round t's payload, then round t+1's control frames carrying
  each node's row about ev = t+1-D, then the evaluation of ev at t+1's
  deadline. K is the number of rounds judged; steps run to K+D-2, and rounds
  K.. carry no payload (they are never judged).
- **The rounds in flight** (`fl`, D-1 of them): what each sender sent, what
  each receiver holds of it, and each receiver's sound set before the first
  evaluation that can fall into the round's arrival period. What a receiver
  holds is fixed when the round is sent: a fragment that is late past e+D is a
  lost one (it costs the budget like any loss), and a frame on the wire stays
  there whatever its sender does later.
- **Counting under the sound set at arrival** (the rx engine drops a frame
  of a sender outside its sound set): the D evaluations of e-D .. e-1 fall
  into e's arrival period, so a node dropped by any of them may be counted
  partially (any prefix of what arrived), one dropped before it counts 0, one
  still in the set at the freeze counts all it holds.
- **A halted node**: halted at the judgement of e-D (at e's deadline) it may
  still have sent part of e's payload (free); its rounds before e were sent
  while it ran.
- **The control-frame offset** changes only instants: e's counts freeze at
  the offset into e+D and e+D's deadline follows it, so the same D
  evaluations fall into e's arrival period. The model covers it unchanged.
- **`Ack = "early"`** (negative control): the row about e still goes out in
  e+1's control frame and is compared there, while the receiver keeps
  counting e's fragments until e+D and commits the final count - the rx
  window widened without moving the ack. TLC's counterexample (D = 2, K = 1,
  B = 1): node 2 sends one fragment, lost to node 0 and late (after the
  boundary into round 1) to node 1; nodes 0 and 1 compare equal rows (2
  counted 0), witness each other and commit node 2's count as 0 and 1.
- **Vacuity**: `VacAllCommitLast` (every node commits round K-1),
  `VacDroppedCounted` (a node outside the set counted), `VacInFlight` (a round
  judged while later rounds with payload are in flight) must be violated;
  `VacDroppedBefore(n)` (counted in e although dropped before the judgement
  of e-n) must hold exactly when D <= n: `VacDeepDrop` (n = 1) holds at D = 1
  and is violated at D = 2, `VacDeeperDrop` (n = 2) holds at D = 2 and is
  violated at D = 3. So the checks do reach the drops that only a pipeline
  allows.
- **For Apalache**, `AnyD` over-approximates the step: the fragments held of
  the judged round are any subset of the nodes that sent it (they may since
  have halted, crashed or come back), a node outside the receiver's sound set
  may be counted partially whenever it was dropped, and `Quiet` lets nodes
  crash at a boundary without voting (a run's first D-1 steps judge nothing).
  Votes, records and uninformed rounds are unchanged: a node votes on X once,
  in X+D's control frame, and judges X at X+D's deadline. The proof uses of a
  row only H5 (nobody counts more of k than k sent), which every D keeps;
  `IndInv` and the lemmas hold as they are. `NoReturnedSender` checks that the
  relaxation is in force: one `Round` step from `IndInit`, no vote cast in it
  counts a node that has come back; it must hold without `AnyD` and be
  violated with it.

## Results

TLC with 32 workers and Apalache with 8 queries at a time, run together on one 48-core
machine (so the times are with the other tool's load). Every row gave the expected verdict.

### A: TLC (`./tlc_all.sh`, N = 3, 32 workers)

K rounds judged, B faults (a lost frame to one peer or a crash; `FaultRounds = 1`: all in round
0), R coordinator attempts, `ret`: crashed nodes come back, D the pipeline depth, F the
fragments a node sends at most in a round.

| row | model | bounds | expected | result | states | time |
|---|---|---|---|---|---|---|
| round_k2b2 | SynsusRound | F1 D1 K2 B2 | OK | OK | 60,523 | 22 s |
| round_k3b2 | SynsusRound | F1 D1 K3 B2 | OK | OK | 729,285 | 76 s |
| round_nomask_k2b2 | SynsusRound `no_mask` | F1 D1 K2 B2 | OK | OK | 68,203 | 24 s |
| round_maskonly_k2b2 | SynsusRound `mask_only` | F1 D1 K2 B2 | violated | Agreement violated | - | 14 s |
| recovery_cand_k2b2 | SynsusRecovery | F1 D1 K2 B2 | OK | OK | 60,523 | 29 s |
| recovery_cand_k3b2 | SynsusRecovery | F1 D1 K3 B2 | OK | OK | 729,285 | 72 s |
| recovery_nomask_k2b2 | SynsusRecovery, round `no_mask` | F1 D1 K2 B2 | violated | RecoverySafe violated | - | 26 s |
| recovery_min_k2b2 | SynsusRecovery `min` | F1 D1 K2 B2 | violated | RecoverySafe violated | - | 13 s |
| ctl_k3b2r2 | SynsusControl | K3 B2 R2 | OK | OK | 15,433,485 | 385 s |
| ctl_ret_k3b2r2 | SynsusControl | K3 B2 R2 ret | OK | OK | 40,169,845 | 703 s |
| ctl_ret_k3b3r1 | SynsusControl | K3 B3 R1 ret, faults in round 0 | OK | OK | 2,080,498 | 70 s |
| refine | MCRefine | K2 B2 R1 ret | OK | OK (refines SynsusLog) | 231,259 | 26 s |
| ctl_eager | SynsusControl `eager` | K3 B2 R2 | violated | DecisionAgreement violated | - | 32 s |
| ctl_nopromise | SynsusControl `nopromise` | K3 B2 R2 | (too short) | OK | 15,951,765 | 496 s |
| ctl_nopromise_k5 | SynsusControl `nopromise` | K5 B2 R2, faults in round 0 | violated | DecisionAgreement violated | - | 4418 s |
| ctl_noinf_ret | SynsusControl `noinf` | K3 B3 R1 ret, faults in round 0 | violated | DecisionAgreement violated | - | 20 s |
| pipe_d2_f1_k2b2 | SynsusRound | F1 D2 K2 B2 | OK | OK | 158,845 | 10 s |
| pipe_d3_f1_k2b2 | SynsusRound | F1 D3 K2 B2 | OK | OK | 122,929 | 8 s |
| pipe_d2_f1_k3b2 | SynsusRound | F1 D2 K3 B2 | OK | OK | 2,178,925 | 53 s |
| pipe_d3_f1_k3b2 | SynsusRound | F1 D3 K3 B2 | OK | OK | 3,277,897 | 74 s |
| pipe_d2_f1_k4b2 | SynsusRound | F1 D2 K4 B2 | OK | OK | 25,352,215 | 543 s |
| pipe_d3_f1_k4b2 | SynsusRound | F1 D3 K4 B2 | OK | OK | 43,834,297 | 863 s |
| pipe_d1_f2_k2b2 | SynsusRound | F2 D1 K2 B2 | OK | OK | 1,124,785 | 203 s |
| pipe_d2_f2_k2b2 | SynsusRound | F2 D2 K2 B2 | OK | OK | 4,131,577 | 128 s |
| pipe_d3_f2_k2b2 | SynsusRound | F2 D3 K2 B2 | OK | OK | 2,272,573 | 64 s |
| pipe_d1_f2_k3b1 | SynsusRound | F2 D1 K3 B1 | OK | OK | 3,076,003 | 265 s |
| pipe_d2_f2_k3b1 | SynsusRound | F2 D2 K3 B1 | OK | OK | 9,760,609 | 254 s |
| pipe_d3_f2_k3b1 | SynsusRound | F2 D3 K3 B1 | OK | OK | 14,267,773 | 339 s |
| pipe_rec_d2_k2b2 | SynsusRecovery | F1 D2 K2 B2 | OK | OK | 158,845 | 10 s |
| pipe_rec_d3_k2b2 | SynsusRecovery | F1 D3 K2 B2 | OK | OK | 122,929 | 10 s |
| pipe_rec_d2_k3b2 | SynsusRecovery | F1 D2 K3 B2 | OK | OK | 2,178,925 | 58 s |
| pipe_d2_early_k1b1 | SynsusRound `Ack = "early"` | F1 D2 K1 B1 | violated | Agreement violated | - | 15 s |
| pipe_d3_early_k1b1 | SynsusRound `Ack = "early"` | F1 D3 K1 B1 | violated | Agreement violated | - | 14 s |
| pipe_d2_vac_commit | VacAllCommitLast | F1 D2 K2 B2 | violated | violated | - | 15 s |
| pipe_d2_vac_dropped / pipe_d3_vac_dropped | VacDroppedCounted | F1 D2 / D3 K2 B2 | violated | violated | - | 14 / 15 s |
| pipe_d3_vac_inflight | VacInFlight | F1 D3 K2 B2 | violated | violated | - | 14 s |
| pipe_d1_deepdrop_k3 | VacDeepDrop | F1 D1 K3 B1 | holds | holds | 57,741 | 8 s |
| pipe_d2_vac_deepdrop | VacDeepDrop | F1 D2 K3 B1 | violated | violated | - | 6 s |
| pipe_d2_deeperdrop_k4 | VacDeeperDrop | F1 D2 K4 B1 | holds | holds | 1,558,965 | 40 s |
| pipe_d3_vac_deeperdrop | VacDeeperDrop | F1 D3 K4 B1 | violated | violated | - | 16 s |

`nopromise` (Start taken without the promise) needs two runs that each commit after their quiet
round - round 0 halts, both Prepares, Start(2) to a node that already promised 3, run 2 commits,
Start(3), run 3 commits - so K >= 5; with faults only in round 0 TLC finds it. The Paxos model (B)
finds it in 8 steps. F = 2, K = 3 with B = 2 does not finish in hours (D = 1 alone passes 18 M
distinct states with as many still queued), so those rows run with B = 1.

`RecoverySafe` over the pipelined round uses every evaluation's row (no control plane); the rounds
still in flight have no rows and no commits, so the rule cuts them, which contradicts nothing.

### B: Apalache (`./ind.sh MODEL`; every obligation NoError, every vacuity check Violated)

**SynsusRoundInd, F = 1** (any number of rounds and faults; every query of these models answered on
its first seed, one conjunct of the negative control `MCRoundIndNoInf` on its second). `AnyD`: the round of every pipeline depth (`MCRoundIndPipe`, `MCRoundIndPipe5`).

| obligation | hypotheses | queries N = 3 / 5 | N = 3 | N = 5 | N = 3, AnyD | N = 5, AnyD |
|---|---|---|---|---|---|---|
| QuorumsOK: `Quorums` = every set of Q nodes | - | 1 / 1 | OK 5 s | OK 25 s | OK 6 s | OK 24 s |
| Init => IndRound, Init => IndInv | - | 2 / 2 | OK 5 s | OK 22 s | OK 7 s | OK 23 s |
| IndInv /\ Next => IndInv' | IndInv | 38 / 38 (per conjunct) | OK 48 s | OK 198 s | OK 78 s | OK 198 s |
| L0 WitMeet: two commits share a witness | I2q | 1 / 1 | OK 4 s | OK 23 s | OK 6 s | OK 18 s |
| **Agreement** | I1, I2w, L0 | 9 / 25 (node pair) | OK 14 s | OK 115 s | OK 19 s | OK 119 s |
| L1 QuorumMeet: a speaking view holds an informed witness | I2q | 1 / 1 | OK 7 s | OK 18 s | OK 6 s | OK 23 s |
| L2a WitHalt: an informed witness has a halt record = its vote | I1, I2w, H1, H3 | 12 / 80 (view x node) | OK 23 s | OK 366 s | OK 23 s | OK 333 s |
| L2 WitnessHalt | L1, L2a at (M, X) | 12 / 80 | OK 23 s | OK 368 s | OK 24 s | OK 350 s |
| L3 CandOfCommit: that record is a candidate | H1, H2, H5, L2 at (M, X) | 12 / 80 | OK 14 s | OK 371 s | OK 23 s | OK 355 s |
| **RuleSafe** | Agreement, L3 at (M, X) | 12 / 80 | OK 17 s | OK 390 s | OK 26 s | OK 397 s |
| `NoReturnedSender` (one Round step) | IndInv | 1 | holds (wanted) | holds (wanted) | Violated (wanted) | Violated (wanted) |
| vacuity: two commits of a round / a commit's round uninformed for a voter / a halt record beside a commit / the candidate case | IndInv | 4 / 4 | all Violated | all Violated | all Violated | all Violated |
| negative control `MCRoundIndNoInf`: the rule without the uninformed round, RuleSafe directly | IndInv | 12 | RuleSafe violated in 3 | - | - | - |

The negative control's counterexamples are the uninformed round: e.g. node 2 commits round 0 with
witness 1, which voted and crashed before its own evaluation (no record); without the exclusion
the view {0, 1} speaks, holds no candidate and cuts the committed round. (From `IndInit`, i.e.
from a state that satisfies `IndInv`, not necessarily a reachable one; the reachable
counterexample is TLC's `ctl_noinf_ret`.)

**SynsusPaxosInd** (any number of attempts, runs, Starts):

| model | Init => IndInv | step | Agreement | bounded search from Init | vacuity |
|---|---|---|---|---|---|
| synsusd, N = 3 | OK | OK (13 conjuncts, 10 s) | OK | - | Violated (both) |
| synsusd, N = 5 | OK | OK (13 conjuncts, 70 s) | OK | - | Violated (both) |
| nopromise, N = 3 | OK | 2 conjuncts violated | (from IndInv: OK) | Agreement violated within 9 steps | Violated |
| eager, N = 3 | OK | 1 conjunct violated | (from IndInv: OK) | Agreement violated within 9 steps | Violated |

## What this covers, and what not

- **Checked**: Agreement of the round at N = 3, with and without the pipeline, for
  (F, D, K, B) = (1, 1..3, 2..3, 2), (1, 2..3, 4, 2), (2, 1..3, 2, 2) and (2, 1..3, 3, 1) by TLC,
  faults anywhere; for any number of rounds and faults and any D, F = 1, N = 3 and 5, Agreement and
  the recovery rule's safety (RuleSafe) inductively by Apalache; the control plane's decision
  agreement and the refinement to the log by TLC at the bounds above, its agreement on decisions
  for any number of attempts by Apalache; every negative control fails as it must.
- **Not checked for D > 1**: the control plane on top (`SynsusControl`, `MCRefine`: activations
  with D quiet rounds and judging from E+D, Prepare / Start timing). A node still votes on a round
  once and the uninformed round is the same, so they need no change in principle; the TLA+ for it
  would move `SynsusControl`'s E = r+1 to E = r+D and the activators' quiet steps to D.
