--------------------------- MODULE Performance ---------------------------
CONSTANTS Workers, Keys, NoOwner, Empty
VARIABLES owner, stage, image, working, requests
vars == <<owner, stage, image, working, requests>>

Init == /\ owner = NoOwner
        /\ stage = [w \in Workers |-> "waiting"]
        /\ image = Empty
        /\ working = "empty"
        /\ requests \in [Workers -> Keys]

Acquire(w) == /\ stage[w] = "waiting"
              /\ owner = NoOwner
              /\ owner' = w
              /\ stage' = [stage EXCEPT ![w] = "locked"]
              /\ working' = "empty"
              /\ UNCHANGED <<image, requests>>

Busy(w) == /\ stage[w] = "waiting"
           /\ owner # NoOwner
           /\ stage' = [stage EXCEPT ![w] = "done"]
           /\ UNCHANGED <<owner, image, working, requests>>

Restore(w) == /\ owner = w
              /\ stage[w] = "locked"
              /\ stage' = [stage EXCEPT ![w] = "prepared"]
              /\ working' = IF image = requests[w] THEN "original" ELSE "empty"
              /\ UNCHANGED <<owner, image, requests>>

Build(w) == /\ owner = w
            /\ stage[w] = "prepared"
            /\ stage' = [stage EXCEPT ![w] = "compiled"]
            /\ working' = "original"
            /\ UNCHANGED <<owner, image, requests>>

Validate(w) == /\ owner = w
               /\ stage[w] = "compiled"
               /\ stage' = [stage EXCEPT ![w] = "validated"]
               /\ UNCHANGED <<owner, image, working, requests>>

Publish(w) == /\ owner = w
              /\ stage[w] = "validated"
              /\ working = "original"
              /\ stage' = [stage EXCEPT ![w] = "published"]
              /\ image' = requests[w]
              /\ UNCHANGED <<owner, working, requests>>

Mutate(w) == /\ owner = w
             /\ stage[w] \in {"validated", "published"}
             /\ stage' = [stage EXCEPT ![w] = "mutating"]
             /\ working' = "mutant"
             /\ UNCHANGED <<owner, image, requests>>

Leave(w) == /\ owner = w
            /\ owner' = NoOwner
            /\ stage' = [stage EXCEPT ![w] = "done"]
            /\ UNCHANGED <<image, working, requests>>

Done == /\ \A w \in Workers: stage[w] = "done"
        /\ UNCHANGED vars

Next == Done \/ \E w \in Workers: Acquire(w) \/ Busy(w) \/ Restore(w) \/ Build(w) \/ Validate(w) \/ Publish(w) \/ Mutate(w) \/ Leave(w)
Spec == Init /\ [][Next]_vars

OwnsWork == \A w \in Workers: stage[w] \notin {"waiting", "done"} => owner = w
PristineBuild == \A w \in Workers: stage[w] \in {"compiled", "validated", "published"} => working = "original"
CacheHasPublisher == image # Empty => \E w \in Workers: requests[w] = image /\ stage[w] \in {"published", "mutating", "done"}
=============================================================================
