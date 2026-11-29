------------------------------ MODULE MCRefine ------------------------------
(* SynsusControl refines SynsusLog: a slot holds what any application holds for   *)
(* that round (a commit or an applied decision), "gap" if an applied cut    *)
(* covers it, "undecided" otherwise.                                       *)
EXTENDS SynsusControl

Cuts == UNION {{e \in Entries(i) : e.cut} : i \in Nodes}
LogBar == [rr \in 0..K |->
             IF Held(rr) # {} THEN [kind |-> "val", v |-> CHOOSE v \in Held(rr) : TRUE]
             ELSE IF \E e \in Cuts : e.rnd <= rr /\ rr < e.E THEN [kind |-> "gap", v |-> Zero]
             ELSE [kind |-> "undecided", v |-> Zero]]

L == INSTANCE SynsusLog WITH log <- LogBar, Rounds <- 0..K, Vals <- [Nodes -> Frags], Blank <- Zero
Refinement == L!LSpec
=============================================================================
