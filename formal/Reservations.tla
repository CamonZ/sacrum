---- MODULE Reservations ----
EXTENDS Integers
\* Atomic checks the budget and charges it in one step, Once releases only a
\* held reservation and Recheck compares the ledger again before dispatch.
CONSTANTS Atomic, Once, Recheck
VARIABLES pc, budget, reserved, safe
vars == <<pc, budget, reserved, safe>>

\* Two requests fill the largest budget, so a third must wait.
Requests == {"a", "b", "c"}
Size(r) == IF r = "c" THEN 1 ELSE 2
Charged == {"held", "running"}
Total == LET n(r) == IF pc[r] \in Charged THEN Size(r) ELSE 0
         IN n("a") + n("b") + n("c")

\* Budget 0 is an expired or missing observation.
Init == /\ pc = [r \in Requests |-> "waiting"]
        /\ budget = 0 /\ reserved = 0 /\ safe = TRUE

Report == /\ \E n \in 1..4 : budget' = n
          /\ UNCHANGED <<pc, reserved, safe>>
Expire == /\ budget' = 0 /\ UNCHANGED <<pc, reserved, safe>>

Fits(r) == reserved + Size(r) <= budget
Check(r) == /\ ~Atomic /\ pc[r] = "waiting" /\ Fits(r)
            /\ pc' = [pc EXCEPT ![r] = "checked"]
            /\ UNCHANGED <<budget, reserved, safe>>
Grant(r) == /\ IF Atomic THEN pc[r] = "waiting" /\ Fits(r) ELSE pc[r] = "checked"
            /\ pc' = [pc EXCEPT ![r] = "held"]
            /\ reserved' = reserved + Size(r)
            /\ safe' = (safe /\ reserved' <= budget)
            /\ UNCHANGED budget

Dispatch(r) == /\ pc[r] = "held" /\ (Recheck => reserved <= budget)
               /\ pc' = [pc EXCEPT ![r] = "running"]
               /\ safe' = (safe /\ reserved <= budget)
               /\ UNCHANGED <<budget, reserved>>
Requeue(r) == /\ pc[r] = "held" /\ reserved > budget
              /\ pc' = [pc EXCEPT ![r] = "waiting"]
              /\ reserved' = reserved - Size(r)
              /\ UNCHANGED <<budget, safe>>

\* Completion, cancellation and owner loss all end here, possibly while waiting.
End(r) == /\ pc[r] \in {"waiting", "checked", "held", "running"}
          /\ pc' = [pc EXCEPT ![r] = "ended"]
          /\ reserved' = IF pc[r] \in Charged THEN reserved - Size(r) ELSE reserved
          /\ UNCHANGED <<budget, safe>>
\* An explicit release can follow the one caused by cancellation.
Repeat(r) == /\ pc[r] = "ended"
             /\ pc' = [pc EXCEPT ![r] = "gone"]
             /\ reserved' = IF Once THEN reserved ELSE reserved - Size(r)
             /\ UNCHANGED <<budget, safe>>

Next == \/ Report \/ Expire
        \/ \E r \in Requests :
             Check(r) \/ Grant(r) \/ Dispatch(r) \/ Requeue(r) \/ End(r) \/ Repeat(r)
Spec == Init /\ [][Next]_vars

WithinBudget == safe
Ledger == reserved = Total
====
