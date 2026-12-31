---- MODULE CheckoutInventory ----
EXTENDS Naturals, Sequences
\* Ordered rejects old generations and sequences, Merge keeps projects omitted
\* by a partial snapshot and Keep leaves owner policy out of discovery.
CONSTANTS Ordered, Merge, Keep
VARIABLES online, sent, gen, seq, present, accepted, policy, owner
vars == <<online, sent, gen, seq, present, accepted, policy, owner>>

Projects == {"p", "q"}
MaxSent == 3
MaxGen == 2

Init == /\ online = FALSE
        /\ sent = <<>>
        /\ gen = 0
        /\ seq = 0
        /\ present = {}
        /\ accepted = {}
        /\ policy = "undecided"
        /\ owner = "undecided"

\* Connecting opens a server-issued generation. Older messages stay in flight.
Connect == /\ ~online
           /\ gen < MaxGen
           /\ online' = TRUE
           /\ gen' = gen + 1
           /\ seq' = 0
           /\ UNCHANGED <<sent, present, accepted, policy, owner>>

Disconnect == /\ online
              /\ online' = FALSE
              /\ UNCHANGED <<sent, gen, seq, present, accepted, policy, owner>>

\* The send index doubles as a sequence because it increases within a generation.
Send(complete, items) ==
    /\ online
    /\ Len(sent) < MaxSent
    /\ sent' = Append(sent, [gen |-> gen, complete |-> complete, items |-> items])
    /\ UNCHANGED <<online, gen, seq, present, accepted, policy, owner>>

\* Any sent message can arrive late, out of order or repeatedly.
Deliver(i) ==
    /\ Ordered => sent[i].gen = gen /\ i > seq
    /\ seq' = i
    /\ accepted' = accepted \cup {i}
    /\ present' = IF sent[i].complete \/ ~Merge
                  THEN sent[i].items
                  ELSE present \cup sent[i].items
    /\ policy' = IF ~Keep /\ "p" \in sent[i].items THEN "allowed" ELSE policy
    /\ UNCHANGED <<online, sent, gen, owner>>

Decide(value) == /\ policy # value
                 /\ policy' = value
                 /\ owner' = value
                 /\ UNCHANGED <<online, sent, gen, seq, present, accepted>>

Next == \/ Connect
        \/ Disconnect
        \/ \E complete \in BOOLEAN, items \in SUBSET Projects : Send(complete, items)
        \/ \E i \in 1..Len(sent) : Deliver(i)
        \/ \E value \in {"allowed", "denied"} : Decide(value)
Spec == Init /\ [][Next]_vars

\* Independent of arrival order and repetition: the newest accepted complete
\* snapshot plus every accepted partial sent after it.
Replaced(i) == \E j \in accepted : j > i /\ sent[j].complete
Expected == UNION {sent[i].items : i \in {j \in accepted : ~Replaced(j)}}

Converges == present = Expected
OwnerDecides == policy = owner
====
