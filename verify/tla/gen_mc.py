#!/usr/bin/env python3
"""gen_mc.py N [pipe]: write MCRoundInd<N>.tla and MCPaxosInd<N>.tla (N odd) - the
Apalache instances of SynsusRoundInd / SynsusPaxosInd for N nodes: the constant
Quorums (every set of Q = N div 2 + 1 nodes) and the split conjunctions ind.sh
runs one query each (Agreement per ordered node pair; the lemmas and RuleSafe
per view of at least Q nodes and node). MCRoundInd.tla / MCRoundInd5.tla are
this script's output for N = 3 / 5 (the N = 3 one without the suffix).
With "pipe": MCRoundIndPipe<N>.tla, the same with AnyD (the round of any
pipeline depth), and no MCPaxosInd."""
import itertools
import sys

n = int(sys.argv[1])
q = n // 2 + 1
pipe = len(sys.argv) > 2 and sys.argv[2] == "pipe"
suffix = ("Pipe" if pipe else "") + ("" if n == 3 else str(n))
S = lambda xs: "{" + ", ".join(map(str, xs)) + "}"
views = [c for k in range(q, n + 1) for c in itertools.combinations(range(n), k)]


def split(name, fmt):
    return name + " ==\n" + "\n".join("    /\\ " + fmt.format(M=S(v), X=x) for v in views for x in range(n)) + "\n"


VARS = '''VARIABLES
    \\* @type: Int;
    r,
    \\* @type: Int -> Str;
    st,
    \\* @type: Int -> Set(Int);
    S,
    \\* @type: Int -> Set(Int);
    Sp,
    \\* @type: Int -> Int;
    haltAt,
    \\* @type: Set({ node: Int, rnd: Int, vec: Set(Int), set: Set(Int), wit: Set(Int) });
    commits,
    \\* @type: Set({ node: Int, rnd: Int, row: Set(Int), set: Set(Int) });
    votes,
    \\* @type: Set({ node: Int, rnd: Int, row: Set(Int), set: Set(Int) });
    halts,
    \\* @type: Set({ node: Int, rnd: Int });
    uninf
'''
AND = " /\\ "
WH = split("WitHaltSplit", "WitHaltAt({M}, {X})")
WNH = split("WitnessHaltSplit", "(QuorumMeetAt({M}, {X})" + AND + "WitHaltAt({M}, {X})) => WitnessHaltAt({M}, {X})")
COC = split("CandOfCommitSplit", "WitnessHaltAt({M}, {X}) => CandOfCommitAt({M}, {X})")
RS = split("RuleSafeSplit", "CandOfCommitAt({M}, {X}) => RuleSafeAt({M}, {X})")
QS = S([S(c) for c in itertools.combinations(range(n), q)])
agr = "AgreementSplit ==\n" + "\n".join(f"    /\\ AgreementAt({x}, {y})" for x in range(n) for y in range(n)) + "\n"
body = f"""---- MODULE MCRoundInd{suffix} ----
N == {n}
Quorums == {QS}
UninfRule == TRUE
AnyD == {"TRUE" if pipe else "FALSE"}
{VARS}INSTANCE SynsusRoundInd

\\* Agreement, one conjunct per ordered pair of committing nodes; the lemmas
\\* and RuleSafe, one conjunct per view of >= Q nodes and node. From L2 on a
\\* conjunct is the step for its own view and node: the previous lemmas at
\\* (M, X), proven for every (M, X), imply this one there.

{agr}
{WH}
{WNH}
{COC}
{RS}====
"""
open(f"MCRoundInd{suffix}.tla", "w").write(body)
pax = open("MCPaxosInd.tla").read().replace("MODULE MCPaxosInd ", f"MODULE MCPaxosInd{suffix} ").replace("N == 3", f"N == {n}")
if suffix and not pipe:
    open(f"MCPaxosInd{suffix}.tla", "w").write(pax)
print(f"MCRoundInd{suffix}.tla: {len(views)} views x {n} nodes = {len(views) * n} conjuncts a lemma; "
      f"{len(list(itertools.combinations(range(n), q)))} quorums")
