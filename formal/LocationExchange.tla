---- MODULE LocationExchange ----
EXTENDS Naturals
\* Cast validates before writes, Locked serializes a daemon's exchanges and
\* Unique is the (user_id, location_id) index.
CONSTANTS Cast, Locked, Unique
VARIABLES pc, bound, issued
vars == <<pc, bound, issued>>

Daemons == {"a1", "a2", "b1"}
Account(d) == IF d = "b1" THEN "b" ELSE "a"
Attempts == Daemons \X {"bad", "retry1", "retry2"}
Daemon(t) == t[1]
Valid(t) == t[2] # "bad"

Init == /\ pc = [t \in Attempts |-> "start"]
        /\ bound = [d \in Daemons |-> FALSE]
        /\ issued = [d \in Daemons |-> 0]

Read(t) ==
    /\ pc[t] = "start"
    /\ Locked => \A u \in Attempts : Daemon(u) = Daemon(t) => pc[u] # "proved"
    /\ pc' = [pc EXCEPT ![t] = IF issued[Daemon(t)] = 0 THEN "proved" ELSE "rejected"]
    /\ UNCHANGED <<bound, issued>>

Taken(t) == \E d \in Daemons \ {Daemon(t)} : Account(d) = Account(Daemon(t)) /\ bound[d]

Commit(t) ==
    /\ pc[t] = "proved"
    /\ IF ~Valid(t)
       THEN /\ pc' = [pc EXCEPT ![t] = IF Cast THEN "rejected" ELSE "raised"]
            /\ UNCHANGED <<bound, issued>>
       ELSE IF Unique /\ Taken(t)
       THEN /\ pc' = [pc EXCEPT ![t] = "rejected"]
            /\ UNCHANGED <<bound, issued>>
       ELSE /\ pc' = [pc EXCEPT ![t] = "ok"]
            /\ bound' = [bound EXCEPT ![Daemon(t)] = TRUE]
            /\ issued' = [issued EXCEPT ![Daemon(t)] = @ + 1]

Done == (\A t \in Attempts : pc[t] \in {"ok", "rejected", "raised"}) /\ UNCHANGED vars
Next == (\E t \in Attempts : Read(t) \/ Commit(t)) \/ Done
Spec == Init /\ [][Next]_vars

Typed == \A t \in Attempts : pc[t] # "raised" /\ (~Valid(t) => pc[t] # "ok")
Once == \A d \in Daemons : issued[d] <= 1 /\ (bound[d] <=> issued[d] = 1)
OneOwner == ~(bound["a1"] /\ bound["a2"])
Isolated == \A t \in Attempts :
    (Daemon(t) = "b1" /\ Valid(t) /\ pc[t] = "rejected") => bound["b1"]
====
