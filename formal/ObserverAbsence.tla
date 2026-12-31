---- MODULE ObserverAbsence ----
EXTENDS Naturals, FiniteSets
\* Detached work never waits for the observer, Capped enforces each location's
\* limit, Adopt recovers a lost owner with its existing execution and Refetch
\* reloads every ticket on rejoin.
CONSTANTS Detached, Capped, Adopt, Refetch
VARIABLES state, dispatched, joined, shown
vars == <<state, dispatched, joined, shown>>

Tickets == 1..6
Home(t) == IF t \in {1, 2, 5} THEN "a" ELSE "b"
Limit(l) == IF l = "a" THEN 2 ELSE 1
Running(l) == {t \in Tickets : Home(t) = l /\ state[t] = 1}

\* 0 is queued, 1 is running and 2 is completed.
Init == /\ state = [t \in Tickets |-> 0] /\ dispatched = [t \in Tickets |-> 0]
        /\ joined = TRUE /\ shown = [t \in Tickets |-> 0]

\* A joined observer receives each commit. An absent one never does.
Move(t, to) == /\ Detached \/ joined
               /\ state' = [state EXCEPT ![t] = to]
               /\ shown' = IF joined THEN [shown EXCEPT ![t] = to] ELSE shown
               /\ UNCHANGED joined

Dispatch(t) == /\ state[t] = 0
               /\ Capped => Cardinality(Running(Home(t))) < Limit(Home(t))
               /\ dispatched' = [dispatched EXCEPT ![t] = @ + 1]
               /\ Move(t, 1)
Complete(t) == state[t] = 1 /\ Move(t, 2) /\ UNCHANGED dispatched
Recover(t) == /\ state[t] = 1 /\ dispatched[t] < 2
              /\ dispatched' = IF Adopt THEN dispatched ELSE [dispatched EXCEPT ![t] = @ + 1]
              /\ UNCHANGED <<state, joined, shown>>

Leave == joined /\ joined' = FALSE /\ UNCHANGED <<state, dispatched, shown>>
Rejoin == /\ ~joined /\ joined' = TRUE
          /\ shown' = IF Refetch THEN state ELSE shown
          /\ UNCHANGED <<state, dispatched>>

Work == \E t \in Tickets : Dispatch(t) \/ Complete(t)
Next == Work \/ (\E t \in Tickets : Recover(t)) \/ Leave \/ Rejoin
\* Rejoining is never fair, so progress must hold for an observer that stays away.
Spec == Init /\ [][Next]_vars /\ WF_vars(Work)

WithinCapacity == \A l \in {"a", "b"} : Cardinality(Running(l)) <= Limit(l)
Once == \A t \in Tickets : dispatched[t] = (IF state[t] = 0 THEN 0 ELSE 1)
Reconciled == joined => shown = state
Progress == <>(\A t \in Tickets : state[t] = 2)
====
