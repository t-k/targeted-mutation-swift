---- MODULE FileExclusion ----
EXTENDS Naturals, FiniteSets

CONSTANTS Files, Limit, StopAfterOne
VARIABLES faulty, active, named, rounds, phase, source
vars == <<faulty, active, named, rounds, phase, source>>

Init ==
    /\ faulty \in SUBSET Files
    /\ active = Files
    /\ named = {}
    /\ rounds = 0
    /\ phase = "build"
    /\ source = {}

\* A failed build can expose only one module, repeat old errors, or name no known file.
Build ==
    /\ phase = "build"
    /\ IF active \cap faulty = {}
       THEN /\ phase' = "done"
            /\ source' = Files \ active
            /\ named' = {}
       ELSE /\ phase' = "failed"
            /\ named' \in SUBSET faulty
            /\ UNCHANGED source
    /\ UNCHANGED <<faulty, active, rounds>>

New == active \cap named
CanRetry == New /= {} /\ New /= active /\ rounds < Limit

Repair ==
    /\ phase = "failed"
    /\ CanRetry /\ ~(StopAfterOne /\ rounds = 1)
    /\ active' = active \ New
    /\ rounds' = rounds + 1
    /\ phase' = "build"
    /\ UNCHANGED <<faulty, named, source>>

Fallback ==
    /\ phase = "failed"
    /\ ~CanRetry \/ (StopAfterOne /\ rounds = 1)
    /\ phase' = "done"
    /\ source' = Files
    /\ UNCHANGED <<faulty, active, named, rounds>>

Step == Build \/ Repair \/ Fallback
Next == Step \/ (phase = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)

Progress == rounds <= Limit /\ rounds <= Cardinality(Files \ active) /\ active /= {}
CorrectRouting ==
    phase = "done" => IF active \cap faulty = {} THEN source = faulty ELSE source = Files
NoPrematureFallback == phase = "done" /\ source = Files => ~CanRetry
Terminates == <>(phase = "done")
====
