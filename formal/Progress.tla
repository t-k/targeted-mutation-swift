------------------------------- MODULE Progress -------------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Candidates, Workers
VARIABLES owner, finished, counted, displayed
vars == <<owner, finished, counted, displayed>>
None == "none"

Init ==
    /\ owner = [c \in Candidates |-> None]
    /\ finished = {}
    /\ counted = {}
    /\ displayed = 0

Claim(c, w) ==
    /\ owner[c] = None
    /\ c \notin finished
    /\ owner' = [owner EXCEPT ![c] = w]
    /\ UNCHANGED <<finished, counted, displayed>>

Finalize(c) ==
    /\ owner[c] # None
    /\ finished' = finished \cup {c}
    /\ owner' = [owner EXCEPT ![c] = None]
    /\ UNCHANGED <<counted, displayed>>

Notify(c, immediate) ==
    /\ c \in finished
    /\ c \notin counted
    /\ counted' = counted \cup {c}
    /\ displayed' =
        IF immediate \/ counted' = Candidates THEN Cardinality(counted') ELSE displayed
    /\ UNCHANGED <<owner, finished>>

Next ==
    \/ \E c \in Candidates, w \in Workers : Claim(c, w)
    \/ \E c \in Candidates : Finalize(c)
    \/ \E c \in Candidates, b \in BOOLEAN : Notify(c, b)

Spec == Init /\ [][Next]_vars
ConfirmedOnly == counted \subseteq finished
DisplayBound == displayed <= Cardinality(counted)
FinalDisplay == counted = Candidates => displayed = Cardinality(Candidates)
Monotone == [][displayed' >= displayed]_vars
==============================================================================
