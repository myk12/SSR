---- MODULE MCPaxosIndNoPromise ----
N == 3
Variant == "nopromise"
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
