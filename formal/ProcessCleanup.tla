-------------------------- MODULE ProcessCleanup --------------------------
VARIABLES phase, occupant, recorded, signaled, graceUsed, escalated

vars == <<phase, occupant, recorded, signaled, graceUsed, escalated>>

Init == /\ phase = "running"
        /\ occupant = "owned"
        /\ recorded = FALSE
        /\ signaled = "none"
        /\ graceUsed = FALSE
        /\ escalated = FALSE

FinishNormally == /\ phase = "running"
                  /\ phase' = "frozen"
                  /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, escalated>>

SendTermGrace == /\ phase = "running"
                 /\ phase' = "grace-term"
                 /\ graceUsed' = TRUE
                 /\ UNCHANGED <<occupant, recorded, signaled, escalated>>

GraceComplete == /\ phase = "grace-term"
                 /\ phase' = "frozen"
                 /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, escalated>>

GraceEscalate == /\ phase = "grace-term"
                 /\ phase' = "frozen"
                 /\ escalated' = TRUE
                 /\ UNCHANGED <<occupant, recorded, signaled, graceUsed>>

FreezeGroup == /\ phase = "running"
               /\ phase' = "frozen"
               /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, escalated>>

RecordChild == /\ phase = "frozen"
               /\ phase' = "recorded"
               /\ recorded' = (occupant = "owned")
               /\ UNCHANGED <<occupant, signaled, graceUsed, escalated>>

ReusePID == /\ phase \in {"grace-term", "frozen", "recorded"}
            /\ occupant = "owned"
            /\ occupant' = "other"
            /\ UNCHANGED <<phase, recorded, signaled, graceUsed, escalated>>

SignalDescendant == /\ phase = "recorded"
                    /\ phase' = "group-cleanup"
                    /\ IF recorded /\ occupant = "owned"
                          THEN /\ signaled' = occupant
                               /\ occupant' = "vacant"
                          ELSE UNCHANGED <<occupant, signaled>>
                    /\ UNCHANGED <<recorded, graceUsed, escalated>>

ReapLeader == /\ phase = "group-cleanup"
              /\ phase' = "reaped"
              /\ UNCHANGED <<occupant, recorded, signaled, graceUsed, escalated>>

Finished == /\ phase = "reaped"
            /\ UNCHANGED vars

Next == FinishNormally \/ SendTermGrace \/ GraceComplete \/ GraceEscalate \/ FreezeGroup \/ RecordChild \/ ReusePID \/ SignalDescendant \/ ReapLeader \/ Finished
Spec == Init /\ [][Next]_vars

SignalOnlyOwned == signaled # "other"
NoOwnedDescendantAfterCleanup == phase \in {"group-cleanup", "reaped"} => occupant # "owned"
EscalationImpliesGrace == escalated => graceUsed
=============================================================================
