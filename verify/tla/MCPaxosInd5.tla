---- MODULE MCPaxosInd5 ----
N == 5
Variant == "synsusd"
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
INSTANCE SynsusPaxosInd
====
