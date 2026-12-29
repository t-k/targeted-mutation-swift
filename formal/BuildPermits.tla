---- MODULE BuildPermits ----
EXTENDS Naturals, FiniteSets

CONSTANTS Workers, Jobs, Limit
VARIABLES waiting, holding, preparing, spawning, building, testing, interrupted, startedLate
vars == <<waiting, holding, preparing, spawning, building, testing, interrupted, startedLate>>

Recheck == TRUE
CheckAtSpawn == TRUE
Width == IF Jobs < Cardinality(Workers) THEN 1 ELSE Jobs \div Cardinality(Workers)
Slots == Jobs \div Width
Busy == holding \cup preparing \cup spawning \cup building
Init ==
    /\ waiting = Workers /\ holding = {} /\ preparing = {} /\ spawning = {}
    /\ building = {} /\ testing = {}
    /\ interrupted = FALSE /\ startedLate = FALSE
Interrupt ==
    /\ ~interrupted
    /\ interrupted' = TRUE
    /\ UNCHANGED <<waiting, holding, preparing, spawning, building, testing, startedLate>>
Acquire(w) ==
    /\ w \in waiting
    /\ (~Limit \/ Cardinality(Busy) < Slots)
    /\ waiting' = waiting \ {w}
    /\ holding' = holding \cup {w}
    /\ UNCHANGED <<preparing, spawning, building, testing, interrupted, startedLate>>
\* The worker checks after acquiring the permit. Preparing file actions takes time.
PrepareOrRelease(w) ==
    /\ w \in holding
    /\ holding' = holding \ {w}
    /\ preparing' = IF interrupted /\ Recheck THEN preparing ELSE preparing \cup {w}
    /\ startedLate' = (startedLate \/ (interrupted /\ w \in preparing'))
    /\ UNCHANGED <<waiting, spawning, building, testing, interrupted>>
\* Each attempt checks again, including retries after ETXTBSY.
AdmitOrRelease(w) ==
    /\ w \in preparing
    /\ preparing' = preparing \ {w}
    /\ spawning' = IF interrupted /\ CheckAtSpawn THEN spawning ELSE spawning \cup {w}
    /\ startedLate' = (startedLate \/ (interrupted /\ w \in spawning'))
    /\ UNCHANGED <<waiting, holding, building, testing, interrupted>>
\* A signal can race an admitted posix_spawnp. An in-flight child still owns a
\* permit until cleanup completes. It cannot proceed to the test after cancellation.
Spawn(w) ==
    /\ w \in spawning
    /\ spawning' = spawning \ {w}
    /\ building' = building \cup {w}
    /\ UNCHANGED <<waiting, holding, preparing, testing, interrupted, startedLate>>
Finish(w) ==
    /\ w \in building
    /\ building' = building \ {w}
    /\ testing' \in (IF interrupted THEN {testing} ELSE {testing, testing \cup {w}})
    /\ UNCHANGED <<waiting, holding, preparing, spawning, interrupted, startedLate>>
Test(w) ==
    /\ w \in testing
    /\ testing' = testing \ {w}
    /\ UNCHANGED <<waiting, holding, preparing, spawning, building, interrupted, startedLate>>
Done == waiting = {} /\ Busy = {} /\ testing = {}
Next == Interrupt \/ (\E w \in Workers : Acquire(w) \/ PrepareOrRelease(w) \/ AdmitOrRelease(w) \/ Spawn(w) \/ Finish(w) \/ Test(w)) \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
WithinBudget == Cardinality(Busy) * Width <= Jobs
NoBuildAfterInterrupt == ~startedLate
Terminates == <>Done
====
