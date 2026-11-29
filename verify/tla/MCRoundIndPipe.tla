---- MODULE MCRoundIndPipe ----
N == 3
Quorums == {{0, 1}, {0, 2}, {1, 2}}
UninfRule == TRUE
AnyD == TRUE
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
INSTANCE SynsusRoundInd

\* Agreement, one conjunct per ordered pair of committing nodes; the lemmas
\* and RuleSafe, one conjunct per view of >= Q nodes and node. From L2 on a
\* conjunct is the step for its own view and node: the previous lemmas at
\* (M, X), proven for every (M, X), imply this one there.

AgreementSplit ==
    /\ AgreementAt(0, 0)
    /\ AgreementAt(0, 1)
    /\ AgreementAt(0, 2)
    /\ AgreementAt(1, 0)
    /\ AgreementAt(1, 1)
    /\ AgreementAt(1, 2)
    /\ AgreementAt(2, 0)
    /\ AgreementAt(2, 1)
    /\ AgreementAt(2, 2)

WitHaltSplit ==
    /\ WitHaltAt({0, 1}, 0)
    /\ WitHaltAt({0, 1}, 1)
    /\ WitHaltAt({0, 1}, 2)
    /\ WitHaltAt({0, 2}, 0)
    /\ WitHaltAt({0, 2}, 1)
    /\ WitHaltAt({0, 2}, 2)
    /\ WitHaltAt({1, 2}, 0)
    /\ WitHaltAt({1, 2}, 1)
    /\ WitHaltAt({1, 2}, 2)
    /\ WitHaltAt({0, 1, 2}, 0)
    /\ WitHaltAt({0, 1, 2}, 1)
    /\ WitHaltAt({0, 1, 2}, 2)

WitnessHaltSplit ==
    /\ (QuorumMeetAt({0, 1}, 0) /\ WitHaltAt({0, 1}, 0)) => WitnessHaltAt({0, 1}, 0)
    /\ (QuorumMeetAt({0, 1}, 1) /\ WitHaltAt({0, 1}, 1)) => WitnessHaltAt({0, 1}, 1)
    /\ (QuorumMeetAt({0, 1}, 2) /\ WitHaltAt({0, 1}, 2)) => WitnessHaltAt({0, 1}, 2)
    /\ (QuorumMeetAt({0, 2}, 0) /\ WitHaltAt({0, 2}, 0)) => WitnessHaltAt({0, 2}, 0)
    /\ (QuorumMeetAt({0, 2}, 1) /\ WitHaltAt({0, 2}, 1)) => WitnessHaltAt({0, 2}, 1)
    /\ (QuorumMeetAt({0, 2}, 2) /\ WitHaltAt({0, 2}, 2)) => WitnessHaltAt({0, 2}, 2)
    /\ (QuorumMeetAt({1, 2}, 0) /\ WitHaltAt({1, 2}, 0)) => WitnessHaltAt({1, 2}, 0)
    /\ (QuorumMeetAt({1, 2}, 1) /\ WitHaltAt({1, 2}, 1)) => WitnessHaltAt({1, 2}, 1)
    /\ (QuorumMeetAt({1, 2}, 2) /\ WitHaltAt({1, 2}, 2)) => WitnessHaltAt({1, 2}, 2)
    /\ (QuorumMeetAt({0, 1, 2}, 0) /\ WitHaltAt({0, 1, 2}, 0)) => WitnessHaltAt({0, 1, 2}, 0)
    /\ (QuorumMeetAt({0, 1, 2}, 1) /\ WitHaltAt({0, 1, 2}, 1)) => WitnessHaltAt({0, 1, 2}, 1)
    /\ (QuorumMeetAt({0, 1, 2}, 2) /\ WitHaltAt({0, 1, 2}, 2)) => WitnessHaltAt({0, 1, 2}, 2)

CandOfCommitSplit ==
    /\ WitnessHaltAt({0, 1}, 0) => CandOfCommitAt({0, 1}, 0)
    /\ WitnessHaltAt({0, 1}, 1) => CandOfCommitAt({0, 1}, 1)
    /\ WitnessHaltAt({0, 1}, 2) => CandOfCommitAt({0, 1}, 2)
    /\ WitnessHaltAt({0, 2}, 0) => CandOfCommitAt({0, 2}, 0)
    /\ WitnessHaltAt({0, 2}, 1) => CandOfCommitAt({0, 2}, 1)
    /\ WitnessHaltAt({0, 2}, 2) => CandOfCommitAt({0, 2}, 2)
    /\ WitnessHaltAt({1, 2}, 0) => CandOfCommitAt({1, 2}, 0)
    /\ WitnessHaltAt({1, 2}, 1) => CandOfCommitAt({1, 2}, 1)
    /\ WitnessHaltAt({1, 2}, 2) => CandOfCommitAt({1, 2}, 2)
    /\ WitnessHaltAt({0, 1, 2}, 0) => CandOfCommitAt({0, 1, 2}, 0)
    /\ WitnessHaltAt({0, 1, 2}, 1) => CandOfCommitAt({0, 1, 2}, 1)
    /\ WitnessHaltAt({0, 1, 2}, 2) => CandOfCommitAt({0, 1, 2}, 2)

RuleSafeSplit ==
    /\ CandOfCommitAt({0, 1}, 0) => RuleSafeAt({0, 1}, 0)
    /\ CandOfCommitAt({0, 1}, 1) => RuleSafeAt({0, 1}, 1)
    /\ CandOfCommitAt({0, 1}, 2) => RuleSafeAt({0, 1}, 2)
    /\ CandOfCommitAt({0, 2}, 0) => RuleSafeAt({0, 2}, 0)
    /\ CandOfCommitAt({0, 2}, 1) => RuleSafeAt({0, 2}, 1)
    /\ CandOfCommitAt({0, 2}, 2) => RuleSafeAt({0, 2}, 2)
    /\ CandOfCommitAt({1, 2}, 0) => RuleSafeAt({1, 2}, 0)
    /\ CandOfCommitAt({1, 2}, 1) => RuleSafeAt({1, 2}, 1)
    /\ CandOfCommitAt({1, 2}, 2) => RuleSafeAt({1, 2}, 2)
    /\ CandOfCommitAt({0, 1, 2}, 0) => RuleSafeAt({0, 1, 2}, 0)
    /\ CandOfCommitAt({0, 1, 2}, 1) => RuleSafeAt({0, 1, 2}, 1)
    /\ CandOfCommitAt({0, 1, 2}, 2) => RuleSafeAt({0, 1, 2}, 2)
====
