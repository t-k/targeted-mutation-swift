---- MODULE E2EReachability ----
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Tests

VARIABLES
    deterministic,
    failing,
    reached,
    phase,
    verdict,
    activeRun,
    traceEvents

vars == <<deterministic, failing, reached, phase, verdict, activeRun, traceEvents>>

TypeOK ==
    /\ deterministic \in BOOLEAN
    /\ failing \in SUBSET Tests
    /\ reached \in SUBSET Tests
    /\ phase \in {"probe", "narrow", "full", "done"}
    /\ verdict \in {"none", "killed", "survivor", "unreached"}
    /\ activeRun \in 0..3
    /\ traceEvents \in SUBSET (1..3)

Init ==
    /\ deterministic \in BOOLEAN
    /\ failing \in SUBSET Tests
    /\ reached \in SUBSET Tests
    /\ (deterministic => failing \subseteq reached)
    /\ phase = "probe"
    /\ verdict = "none"
    /\ activeRun = 0
    /\ traceEvents = {}

DecideFromProbe ==
    /\ phase = "probe"
    /\ IF deterministic /\ reached = {}
       THEN /\ phase' = "done"
            /\ verdict' = "unreached"
            /\ activeRun' = activeRun
            /\ traceEvents' = traceEvents
       ELSE IF reached /= {} /\ reached /= Tests
       THEN /\ phase' = "narrow"
            /\ verdict' = "none"
            /\ activeRun' = 1
            /\ traceEvents' = {1}
       ELSE /\ phase' = "full"
            /\ verdict' = "none"
            /\ activeRun' = 2
            /\ traceEvents' = {2}
    /\ UNCHANGED <<deterministic, failing, reached>>

RunNarrow ==
    /\ phase = "narrow"
    /\ IF (failing \cap reached) /= {}
       THEN /\ phase' = "done"
            /\ verdict' = "killed"
            /\ activeRun' = activeRun
            /\ traceEvents' = traceEvents
       ELSE IF deterministic
       THEN /\ phase' = "done"
            /\ verdict' = "survivor"
            /\ activeRun' = activeRun
            /\ traceEvents' = traceEvents
       ELSE /\ phase' = "full"
            /\ verdict' = "none"
            /\ activeRun' = 3
            /\ traceEvents' = {3}
    /\ UNCHANGED <<deterministic, failing, reached>>

RunFull ==
    /\ phase = "full"
    /\ phase' = "done"
    /\ verdict' = IF failing /= {} THEN "killed" ELSE "survivor"
    /\ UNCHANGED <<deterministic, failing, reached, activeRun, traceEvents>>

Stutter ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next ==
    \/ DecideFromProbe
    \/ RunNarrow
    \/ RunFull
    \/ Stutter

Spec == Init /\ [][Next]_vars

NoFalseSurvivor ==
    (phase = "done" /\ verdict \in {"survivor", "unreached"}) => failing = {}

NoFalseKill ==
    (phase = "done" /\ verdict = "killed") => failing /= {}

TraceIsolation ==
    activeRun > 0 => traceEvents = {activeRun}

====
