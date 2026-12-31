---- MODULE RunHistory ----
EXTENDS Naturals, Sequences, FiniteSets
\* Immutable orders rows by insertion rather than latest change. Keyset resumes
\* strictly below the last row received rather than after a count of rows.
CONSTANTS Immutable, Keyset
VARIABLES inserted, version, clock, start, pages, held, done, passes
vars == <<inserted, version, clock, start, pages, held, done, passes>>

\* Row r is the r-th insertion. version[r] is the clock of its latest change.
Rows == 1..4
MaxClock == 5
Existing == 1..inserted
Key(r) == IF Immutable THEN r ELSE version[r]

Init == /\ inserted = 2 /\ clock = 2 /\ version = [r \in Rows |-> IF r <= 2 THEN r ELSE 0]
        /\ start = [rows |-> 1..2, clock |-> 2] /\ pages = <<>>
        /\ held = [r \in Rows |-> 0] /\ done = FALSE /\ passes = 1

Insert == /\ inserted < 4 /\ clock < MaxClock
          /\ inserted' = inserted + 1 /\ clock' = clock + 1
          /\ version' = [version EXCEPT ![inserted + 1] = clock + 1]
          /\ UNCHANGED <<start, pages, held, done, passes>>

Change(r) == /\ r \in Existing /\ clock < MaxClock
             /\ clock' = clock + 1 /\ version' = [version EXCEPT ![r] = clock + 1]
             /\ UNCHANGED <<inserted, start, pages, held, done, passes>>

\* Newest row the next one-row page may return.
Below == {r \in Existing : pages = <<>> \/ Key(r) < pages[Len(pages)].key}
Newest(S) == {r \in S : \A other \in S : Key(other) <= Key(r)}
Ranked(n) == {r \in Existing : Cardinality({o \in Existing : Key(o) > Key(r)}) = n}
Page == IF Keyset THEN Newest(Below) ELSE Ranked(Len(pages))

\* A response lost to a disconnect leaves every variable unchanged, so the
\* client asks again with the cursor it still holds.
Read == /\ ~done
        /\ IF Page = {}
           THEN done' = TRUE /\ UNCHANGED <<pages, held>>
           ELSE \E r \in Page :
                /\ pages' = Append(pages, [row |-> r, key |-> Key(r)])
                /\ held' = [held EXCEPT ![r] = version[r]]
                /\ UNCHANGED done
        /\ UNCHANGED <<inserted, version, clock, start, passes>>

\* Reconnecting reloads from the newest row and replaces held rows by ID.
Reconnect == /\ passes < 2
             /\ passes' = passes + 1 /\ pages' = <<>> /\ done' = FALSE
             /\ start' = [rows |-> Existing, clock |-> clock]
             /\ UNCHANGED <<inserted, version, clock, held>>

Next == Insert \/ (\E r \in Rows : Change(r)) \/ Read \/ Reconnect
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars

Received == {pages[i].row : i \in 1..Len(pages)}
Once == Cardinality(Received) = Len(pages)
Complete == done => start.rows \subseteq Received
Converged == (done /\ start.clock = clock) => \A r \in Existing : held[r] = version[r]
====
