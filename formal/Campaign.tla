------------------------------ MODULE Campaign ------------------------------
EXTENDS FiniteSets

CONSTANTS Jobs, Workers
VARIABLES baseline, pending, holds, edited, outcome, durable
vars == <<baseline, pending, holds, edited, outcome, durable>>

None == "none"
Verdicts == {"killed", "survived", "error"}
Init ==
    /\ baseline = "unknown"
    /\ pending = Jobs
    /\ holds = [w \in Workers |-> None]
    /\ edited = [w \in Workers |-> FALSE]
    /\ outcome = [j \in Jobs |-> None]
    /\ durable = {}

Baseline(ok) ==
    /\ baseline = "unknown"
    /\ baseline' = IF ok THEN "ready" ELSE "failed"
    /\ UNCHANGED <<pending, holds, edited, outcome, durable>>

Claim(w, j) ==
    /\ baseline = "ready"
    /\ j \in pending
    /\ holds[w] = None
    /\ pending' = pending \ {j}
    /\ holds' = [holds EXCEPT ![w] = j]
    /\ UNCHANGED <<baseline, edited, outcome, durable>>

Apply(w) ==
    /\ holds[w] # None
    /\ ~edited[w]
    /\ outcome[holds[w]] = None
    /\ edited' = [edited EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<baseline, pending, holds, outcome, durable>>

Assess(w, route, confirmed, verdict) ==
    /\ holds[w] # None
    /\ outcome[holds[w]] = None
    /\ IF route = "source" THEN edited[w] ELSE ~edited[w]
    /\ outcome' = [outcome EXCEPT ![holds[w]] = IF confirmed THEN verdict ELSE "error"]
    /\ UNCHANGED <<baseline, pending, holds, edited, durable>>

Restore(w) ==
    /\ edited[w]
    /\ outcome[holds[w]] # None
    /\ edited' = [edited EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<baseline, pending, holds, outcome, durable>>

Publish(w) ==
    /\ holds[w] # None
    /\ outcome[holds[w]] # None
    /\ ~edited[w]
    /\ durable' = IF outcome[holds[w]] = "error" THEN durable ELSE durable \cup {holds[w]}
    /\ holds' = [holds EXCEPT ![w] = None]
    /\ UNCHANGED <<baseline, pending, edited, outcome>>

Crash ==
    /\ pending' = Jobs \ durable
    /\ holds' = [w \in Workers |-> None]
    /\ edited' = [w \in Workers |-> FALSE]
    /\ outcome' = [j \in Jobs |-> IF j \in durable THEN outcome[j] ELSE None]
    /\ baseline' = "unknown"
    /\ UNCHANGED durable

ResetOnMismatch ==
    /\ baseline = "unknown"
    /\ \A w \in Workers : holds[w] = None /\ ~edited[w]
    /\ pending' = Jobs
    /\ outcome' = [j \in Jobs |-> None]
    /\ durable' = {}
    /\ UNCHANGED <<baseline, holds, edited>>

Next ==
    \/ \E ok \in BOOLEAN : Baseline(ok)
    \/ \E w \in Workers, j \in Jobs : Claim(w, j)
    \/ \E w \in Workers : Apply(w) \/ Restore(w) \/ Publish(w)
    \/ \E w \in Workers, r \in {"source", "shared"}, c \in BOOLEAN, v \in Verdicts : Assess(w, r, c, v)
    \/ Crash
    \/ ResetOnMismatch

Spec == Init /\ [][Next]_vars

Exclusive ==
    \A w1, w2 \in Workers : (w1 # w2 /\ holds[w1] # None) => holds[w1] # holds[w2]
RestoredBeforePublish ==
    \A w \in Workers : edited[w] => holds[w] \notin durable
DurableHasVerdict ==
    \A j \in durable : outcome[j] \in {"killed", "survived"}
NoClaimBeforeBaseline ==
    baseline # "ready" => \A w \in Workers : holds[w] = None
=============================================================================
