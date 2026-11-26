-------------------------- MODULE ProcessCleanup --------------------------
VARIABLES phase, occupant, recorded, signaled

vars == <<phase, occupant, recorded, signaled>>

Init == /\ phase = "running"
        /\ occupant = "owned"
        /\ recorded = FALSE
        /\ signaled = "none"

FinishNormally == /\ phase = "running"
                  /\ phase' = "reaped"
                  /\ occupant' = "vacant"
                  /\ UNCHANGED <<recorded, signaled>>

FreezeGroup == /\ phase = "running"
               /\ phase' = "frozen"
               /\ UNCHANGED <<occupant, recorded, signaled>>

RecordChild == /\ phase = "frozen"
               /\ phase' = "recorded"
               /\ recorded' = (occupant = "owned")
               /\ UNCHANGED <<occupant, signaled>>

ReusePID == /\ phase \in {"frozen", "recorded"}
            /\ occupant = "owned"
            /\ occupant' = "other"
            /\ UNCHANGED <<phase, recorded, signaled>>

SignalDescendant == /\ phase = "recorded"
                    /\ phase' = "group-cleanup"
                    /\ IF recorded /\ occupant = "owned"
                          THEN /\ signaled' = occupant
                               /\ occupant' = "vacant"
                          ELSE UNCHANGED <<occupant, signaled>>
                    /\ UNCHANGED recorded

ReapLeader == /\ phase = "group-cleanup"
              /\ phase' = "reaped"
              /\ UNCHANGED <<occupant, recorded, signaled>>

Finished == /\ phase = "reaped"
            /\ UNCHANGED vars

Next == FinishNormally \/ FreezeGroup \/ RecordChild \/ ReusePID \/ SignalDescendant \/ ReapLeader \/ Finished
Spec == Init /\ [][Next]_vars

SignalOnlyOwned == signaled # "other"
NoOwnedDescendantAfterCleanup == phase \in {"group-cleanup", "reaped"} => occupant # "owned"
=============================================================================
