--------------------------- MODULE SimulatorPool ---------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS
    Workers,       \* e.g. {1, 2, 3} where 1 is the base simulator, 2..N are clones
    BaseID         \* e.g. 1

ASSUME BaseID \in Workers

VARIABLES
    phase,         \* "init" | "cloning" | "running" | "draining" | "cleaning" | "done"
    created,       \* subset of Workers that exist as simulator devices (always includes BaseID)
    registered,    \* subset of Workers whose UDID was returned and recorded in pool
    activeWorkers, \* subset of Workers currently executing xcodebuild
    interrupted,   \* BOOLEAN: SIGINT/SIGTERM received
    cloneFailed    \* BOOLEAN: simctl clone failed mid-way

vars == <<phase, created, registered, activeWorkers, interrupted, cloneFailed>>

Clones == Workers \ {BaseID}

TypeOK ==
    /\ phase \in {"init", "cloning", "running", "draining", "cleaning", "done"}
    /\ created \subseteq Workers
    /\ registered \subseteq Clones
    /\ activeWorkers \subseteq Workers
    /\ interrupted \in BOOLEAN
    /\ cloneFailed \in BOOLEAN

Init ==
    /\ phase = "init"
    /\ created = {BaseID}
    /\ registered = {}
    /\ activeWorkers = {}
    /\ interrupted = FALSE
    /\ cloneFailed = FALSE

StartCloning ==
    /\ phase = "init"
    /\ phase' = "cloning"
    /\ UNCHANGED <<created, registered, activeWorkers, interrupted, cloneFailed>>

\* simctl clone creates device on host (may be interrupted before UDID is registered!)
CloneCreateDevice(w) ==
    /\ phase = "cloning"
    /\ w \in Clones
    /\ w \notin created
    /\ ~interrupted
    /\ ~cloneFailed
    /\ created' = created \cup {w}
    /\ UNCHANGED <<phase, registered, activeWorkers, interrupted, cloneFailed>>

\* UDID returned and recorded in pool
CloneRegister(w) ==
    /\ phase = "cloning"
    /\ w \in created \cap Clones
    /\ w \notin registered
    /\ ~interrupted
    /\ ~cloneFailed
    /\ registered' = registered \cup {w}
    /\ UNCHANGED <<phase, created, activeWorkers, interrupted, cloneFailed>>

\* simctl clone fails mid-way
CloneFail ==
    /\ phase = "cloning"
    /\ ~cloneFailed
    /\ cloneFailed' = TRUE
    /\ phase' = "cleaning"
    /\ UNCHANGED <<created, registered, activeWorkers, interrupted>>

\* All clones registered -> start running workers
FinishCloning ==
    /\ phase = "cloning"
    /\ registered = Clones
    /\ ~interrupted
    /\ ~cloneFailed
    /\ phase' = "running"
    /\ UNCHANGED <<created, registered, activeWorkers, interrupted, cloneFailed>>

StartWorker(w) ==
    /\ phase = "running"
    /\ w \in created
    /\ w \notin activeWorkers
    /\ ~interrupted
    /\ activeWorkers' = activeWorkers \cup {w}
    /\ UNCHANGED <<phase, created, registered, interrupted, cloneFailed>>

FinishWorker(w) ==
    /\ phase \in {"running", "draining"}
    /\ w \in activeWorkers
    /\ activeWorkers' = activeWorkers \ {w}
    /\ UNCHANGED <<phase, created, registered, interrupted, cloneFailed>>

BeginDrain ==
    /\ phase = "running"
    /\ phase' = "draining"
    /\ UNCHANGED <<created, registered, activeWorkers, interrupted, cloneFailed>>

\* Interrupt can happen during cloning or running
ReceiveInterrupt ==
    /\ phase \in {"cloning", "running"}
    /\ ~interrupted
    /\ interrupted' = TRUE
    /\ phase' = IF phase = "cloning" THEN "cleaning" ELSE "draining"
    /\ UNCHANGED <<created, registered, activeWorkers, cloneFailed>>

\* Transition from draining to cleaning ONLY after all active workers have exited
BeginCleanup ==
    /\ phase = "draining"
    /\ activeWorkers = {}
    /\ phase' = "cleaning"
    /\ UNCHANGED <<created, registered, activeWorkers, interrupted, cloneFailed>>

\* Cleanup deletes any clone in `created` (found via registered UDID OR name-prefix scan),
\* NEVER BaseID, even when interrupted = TRUE.
CleanupDeleteClone(w) ==
    /\ phase = "cleaning"
    /\ w \in created \cap Clones
    /\ activeWorkers = {}
    /\ created' = created \ {w}
    /\ registered' = registered \ {w}
    /\ UNCHANGED <<phase, activeWorkers, interrupted, cloneFailed>>

FinishCleanup ==
    /\ phase = "cleaning"
    /\ (created \cap Clones) = {}
    /\ phase' = "done"
    /\ UNCHANGED <<created, registered, activeWorkers, interrupted, cloneFailed>>

Next ==
    \/ StartCloning
    \/ \E w \in Clones: CloneCreateDevice(w)
    \/ \E w \in Clones: CloneRegister(w)
    \/ CloneFail
    \/ FinishCloning
    \/ \E w \in Workers: StartWorker(w)
    \/ \E w \in Workers: FinishWorker(w)
    \/ BeginDrain
    \/ ReceiveInterrupt
    \/ BeginCleanup
    \/ \E w \in Clones: CleanupDeleteClone(w)
    \/ FinishCleanup

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

\* Safety Invariants:
BaseNeverDeleted == BaseID \in created
NoCleanupWhileWorkersActive == (phase = "cleaning") => (activeWorkers = {})
NoLeakedClonesAtDone == (phase = "done") => (created = {BaseID} /\ registered = {})
WorkersOnlyUseExistingDevices == activeWorkers \subseteq created

=============================================================================
