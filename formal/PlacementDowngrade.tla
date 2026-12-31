---- MODULE PlacementDowngrade ----
EXTENDS Naturals
\* Everywhere runs the check on every worker, Restart ends admissions that already
\* read the old setting and Descendants counts children of a finished root.
CONSTANTS Everywhere, Restart, Descendants
VARIABLES enabled, admitting, passed, root, child, trees, down
vars == <<enabled, admitting, passed, root, child, trees, down>>

Workers == {"a", "b"}

\* One distributed tree at a time. 0 is absent, 1 is active and 2 is terminal.
Init == /\ enabled \in [Workers -> BOOLEAN] /\ admitting = [w \in Workers |-> FALSE]
        /\ passed = [w \in Workers |-> FALSE]
        /\ root = 0 /\ child = 0 /\ trees = 0 /\ down = FALSE
Active == root = 1 \/ child = 1
Counted == root = 1 \/ (Descendants /\ child = 1)

\* A root reads the setting first and commits its policy later.
Read(w) == /\ enabled[w] /\ ~admitting[w] /\ ~down
           /\ admitting' = [admitting EXCEPT ![w] = TRUE]
           /\ UNCHANGED <<enabled, passed, root, child, trees, down>>
Commit(w) == /\ admitting[w] /\ ~Active /\ trees < 2
             /\ admitting' = [admitting EXCEPT ![w] = FALSE]
             /\ root' = 1 /\ child' = 0 /\ trees' = trees + 1
             /\ UNCHANGED <<enabled, passed, down>>
Spawn == /\ root = 1 /\ child = 0 /\ child' = 1
         /\ UNCHANGED <<enabled, admitting, passed, root, trees, down>>
EndRoot == /\ root = 1 /\ root' = 2
           /\ UNCHANGED <<enabled, admitting, passed, child, trees, down>>
EndChild == /\ child = 1 /\ child' = 2
            /\ UNCHANGED <<enabled, admitting, passed, root, trees, down>>

Disable(w) == /\ enabled[w] /\ enabled' = [enabled EXCEPT ![w] = FALSE]
              /\ admitting' = IF Restart THEN [admitting EXCEPT ![w] = FALSE] ELSE admitting
              /\ UNCHANGED <<passed, root, child, trees, down>>
\* A refused check changes nothing and is repeated after draining.
Check(w) == /\ ~enabled[w] /\ ~Counted /\ ~passed[w]
            /\ passed' = [passed EXCEPT ![w] = TRUE]
            /\ UNCHANGED <<enabled, admitting, root, child, trees, down>>
Downgrade == /\ ~down /\ down' = TRUE
             /\ IF Everywhere THEN \A w \in Workers : passed[w] ELSE \E w \in Workers : passed[w]
             /\ UNCHANGED <<enabled, admitting, passed, root, child, trees>>
\* The older release is out of scope, so its first state is the last one here.
Finished == down /\ UNCHANGED vars

Next == \/ \E w \in Workers : Read(w) \/ Commit(w) \/ Disable(w) \/ Check(w)
        \/ Spawn \/ EndRoot \/ EndChild \/ Downgrade \/ Finished
Spec == /\ Init /\ [][Next]_vars
        /\ \A w \in Workers : WF_vars(Disable(w)) /\ WF_vars(Check(w))
        /\ WF_vars(EndRoot) /\ WF_vars(EndChild) /\ WF_vars(Downgrade)

Recoverable == down => ~Active
Progress == <>down
====
