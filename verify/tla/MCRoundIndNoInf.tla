---- MODULE MCRoundIndNoInf ----
N == 3
Quorums == {{0, 1}, {0, 2}, {1, 2}}
UninfRule == FALSE
AnyD == FALSE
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

\* NEGATIVE CONTROL: the rule without the uninformed round. RuleSafe from
\* IndInit directly (one conjunct per view and node), to be VIOLATED.
RuleSafeDirectSplit ==
    /\ RuleSafeAt({0, 1}, 0)
    /\ RuleSafeAt({0, 1}, 1)
    /\ RuleSafeAt({0, 1}, 2)
    /\ RuleSafeAt({0, 2}, 0)
    /\ RuleSafeAt({0, 2}, 1)
    /\ RuleSafeAt({0, 2}, 2)
    /\ RuleSafeAt({1, 2}, 0)
    /\ RuleSafeAt({1, 2}, 1)
    /\ RuleSafeAt({1, 2}, 2)
    /\ RuleSafeAt({0, 1, 2}, 0)
    /\ RuleSafeAt({0, 1, 2}, 1)
    /\ RuleSafeAt({0, 1, 2}, 2)
====
