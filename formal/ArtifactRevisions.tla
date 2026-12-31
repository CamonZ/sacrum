---- MODULE ArtifactRevisions ----
EXTENDS Naturals, Sequences, FiniteSets
\* Locked reads the current row FOR UPDATE, Archive copies it before replacement
\* and Dedupe skips an execution that already produced a revision.
CONSTANTS Locked, Archive, Dedupe
VARIABLES pc, seen, current, archived, log
vars == <<pc, seen, current, archived, log>>

\* One execution delivered twice, a competing execution and an unattributed edit.
Writes == {"a1", "a2", "b1", "edit"}
Producer(w) == CASE w \in {"a1", "a2"} -> "a" [] w = "b1" -> "b" [] OTHER -> "none"

Legacy == [number |-> 1, bytes |-> "legacy", producer |-> "none"]
Init == /\ pc = [w \in Writes |-> "start"]
        /\ seen = [w \in Writes |-> Legacy]
        /\ current = Legacy /\ archived = {} /\ log = <<Legacy>>

Read(w) ==
    /\ pc[w] = "start"
    /\ Locked => \A other \in Writes : pc[other] # "read"
    /\ pc' = [pc EXCEPT ![w] = "read"]
    /\ seen' = [seen EXCEPT ![w] = current]
    /\ UNCHANGED <<current, archived, log>>

Produced(w) == /\ Producer(w) # "none"
               /\ \E r \in archived \cup {seen[w]} : r.producer = Producer(w)

Commit(w) ==
    /\ pc[w] = "read"
    /\ pc' = [pc EXCEPT ![w] = "done"]
    /\ UNCHANGED seen
    /\ IF Dedupe /\ Produced(w)
       THEN UNCHANGED <<current, archived, log>>
       ELSE LET next == [number |-> seen[w].number + 1, bytes |-> w,
                         producer |-> Producer(w)]
            IN /\ current' = next
               /\ archived' = IF Archive THEN archived \cup {seen[w]} ELSE archived
               /\ log' = Append(log, next)

Done == (\A w \in Writes : pc[w] = "done") /\ UNCHANGED vars
Next == (\E w \in Writes : Read(w) \/ Commit(w)) \/ Done
Spec == Init /\ [][Next]_vars

Preserved == \A i \in 1..Len(log) : log[i] \in archived \cup {current}
Numbered == \A i \in 1..Len(log) : log[i].number = i
Latest == current = log[Len(log)]
Once == \A p \in {"a", "b"} :
    Cardinality({i \in 1..Len(log) : log[i].producer = p}) <= 1
====
