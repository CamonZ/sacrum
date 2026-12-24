---- MODULE Admission ----
EXTENDS Naturals
CONSTANT Guard
VARIABLES kind, remaining, pending, wake, online, executions
vars == <<kind, remaining, pending, wake, online, executions>>
Init == /\ kind \in {"none", "root", "child"}
        /\ remaining = 2 /\ pending = {} /\ wake = FALSE /\ online = TRUE /\ executions = 0

Complete == /\ remaining > 0 /\ remaining' = remaining - 1
            /\ wake' = (remaining = 1)
            /\ UNCHANGED <<kind, pending, online, executions>>
Lose == /\ wake /\ wake' = FALSE
        /\ UNCHANGED <<kind, remaining, pending, online, executions>>
Crash == /\ online /\ online' = FALSE /\ pending' = {} /\ wake' = FALSE
         /\ UNCHANGED <<kind, remaining, executions>>
Restart == /\ ~online /\ online' = TRUE
           /\ UNCHANGED <<kind, remaining, pending, wake, executions>>

Read(source) ==
    LET ready == (~Guard \/ remaining = 0) /\ executions = 0
    IN /\ online
       /\ kind' = IF ready /\ kind = "none" THEN "root" ELSE kind
       /\ pending' = IF ready THEN pending \cup {source} ELSE pending
       /\ UNCHANGED <<remaining, online, executions>>
Manual == /\ kind # "child" /\ Read("manual") /\ UNCHANGED wake
Recover == /\ kind # "none" /\ Read("scan") /\ UNCHANGED wake
Notify == /\ wake /\ Read("notify") /\ wake' = FALSE

Commit(source) ==
    /\ source \in pending
    /\ pending' = pending \ {source}
    /\ executions' = IF executions = 0 /\ (~Guard \/ remaining = 0)
                     THEN executions + 1 ELSE executions
    /\ UNCHANGED <<kind, remaining, wake, online>>
Dispatch == \E source \in pending : Commit(source)
Next == Complete \/ Lose \/ Crash \/ Restart \/ Manual \/ Recover \/ Notify \/ Dispatch
Spec == Init /\ [][Next]_vars /\ WF_vars(Recover) /\ WF_vars(Dispatch)
Safe == remaining = 0 \/ executions = 0
Unique == executions <= 1
Progress == (<>[]online) => ((kind # "none" /\ remaining = 0) ~> (executions = 1))
====
