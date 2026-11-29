-------------------------- MODULE ProcessCleanup --------------------------
VARIABLES phase, occupant, recorded, signaled, graceUsed, exitedDuringGrace, escalated

vars == <<phase, occupant, recorded, signaled, graceUsed, exitedDuringGrace, escalated>>

Init == /\ phase = "running"
        /\ occupant = "owned"
        /\ recorded = FALSE
        /\ signaled = "none"
        /\ graceUsed = FALSE
        /\ exitedDuringGrace = FALSE
        /\ escalated = FALSE

FinishNormally == /\ phase = "running"
                  /\ phase' = "frozen"
                  /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, exitedDuringGrace, escalated>>

SendTermGrace == /\ phase = "running"
                 /\ phase' = "grace-term"
                 /\ graceUsed' = TRUE
                 /\ UNCHANGED <<occupant, recorded, signaled, exitedDuringGrace, escalated>>

GraceComplete == /\ phase = "grace-term"
                 /\ phase' = "frozen"
                 /\ exitedDuringGrace' = TRUE
                 /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, escalated>>

GraceEscalate == /\ phase = "grace-term"
                 /\ phase' = "frozen"
                 /\ escalated' = TRUE
                 /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, exitedDuringGrace>>

FreezeGroup == /\ phase = "running"
               /\ phase' = "frozen"
               /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, exitedDuringGrace, escalated>>

RecordChild == /\ phase = "frozen"
               /\ phase' = "recorded"
               /\ recorded' = (occupant = "owned")
               /\ UNCHANGED <<occupant, signaled, graceUsed, exitedDuringGrace, escalated>>

ReusePID == /\ phase \in {"grace-term", "frozen", "recorded"}
            /\ occupant = "owned"
            /\ occupant' = "other"
            /\ UNCHANGED <<phase, recorded, signaled, graceUsed, exitedDuringGrace, escalated>>

SignalDescendant == /\ phase = "recorded"
                    /\ phase' = "group-cleanup"
                    /\ IF recorded /\ occupant = "owned"
                          THEN /\ signaled' = occupant
                               /\ occupant' = "vacant"
                          ELSE UNCHANGED <<occupant, signaled>>
                    /\ UNCHANGED <<recorded, graceUsed, exitedDuringGrace, escalated>>

ReapLeader == /\ phase = "group-cleanup"
              /\ phase' = "reaped"
              /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, exitedDuringGrace, escalated>>

Finished == /\ phase = "reaped"
            /\ UNCHANGED vars

Next == FinishNormally \/ SendTermGrace \/ GraceComplete \/ GraceEscalate \/ FreezeGroup \/ RecordChild \/ ReusePID \/ SignalDescendant \/ ReapLeader \/ Finished
Spec == Init /\ [][Next]_vars

SignalOnlyOwned == signaled # "other"
NoOwnedDescendantAfterCleanup == phase \in {"group-cleanup", "reaped"} => occupant # "owned"
EscalationImpliesGrace == escalated => graceUsed
ExitedDuringGraceImpliesGrace == exitedDuringGrace => graceUsed
GraceOutcomeMutuallyExclusive == ~(exitedDuringGrace /\ escalated)
=============================================================================
