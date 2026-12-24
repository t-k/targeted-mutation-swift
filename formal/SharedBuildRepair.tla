---- MODULE SharedBuildRepair ----
EXTENDS Naturals, FiniteSets, TLC

\* One edit per site. `fault` says what the compiler rejects:
\*   none         nothing
\*   alternative  the replacement itself, in any build
\*   helper       the generic helper, but not the plain source alternatives. A `-` of another module is one: the helper asks
\*                for AdditiveArithmetic, which the type does not have, and the written `a - b` compiles.
\*   context      the replacement next to the original expression, with which it has to share a type, but not on its own
\*   place        every way to switch the site, but not a build of the edit alone
\* `form` says how the shared build holds the edit. A `probe` is only type checked, apart from the original expression.
\* `traced` says whether the processes that run the code pass on their events. The control run sees `reached` only then.
CONSTANTS Edits, MaxRounds, ReportsRepeatedErrorAsNonViable, ReportsHelperErrorAsNonViable,
          ReportsContextErrorAsNonViable, ForgetsEditsAtTheLimit, TrustsAnEmptyTrace

VARIABLES fault, reached, traced, form, round, build, outcome

vars == <<fault, reached, traced, form, round, build, outcome>>

Faults == {"none", "alternative", "helper", "context", "place"}
Forms == {"helper", "written", "probe", "dropped", "nonViable"}
Outcomes == {"open", "replayed", "unreached", "non-viable", "source"}

Switched == {e \in Edits : form[e] \in {"helper", "written"}}
Emitted == {e \in Edits : form[e] \in {"helper", "written", "probe"}}
Rejected(e) ==
    \/ fault[e] = "alternative"
    \/ fault[e] = "place" /\ form[e] /= "probe"
    \/ fault[e] = "helper" /\ form[e] = "helper"
    \/ fault[e] = "context" /\ form[e] \in {"helper", "written"}
Faulty == {e \in Emitted : Rejected(e)}
Observed == IF traced THEN reached ELSE {}

TypeOK ==
    /\ fault \in [Edits -> Faults]
    /\ reached \in SUBSET Edits
    /\ traced \in BOOLEAN
    /\ form \in [Edits -> Forms]
    /\ round \in 0..MaxRounds
    /\ build \in {"pending", "failed", "passed", "abandoned", "done"}
    /\ outcome \in [Edits -> Outcomes]

Init ==
    /\ fault \in [Edits -> Faults]
    /\ reached \in SUBSET Edits
    /\ traced \in BOOLEAN
    /\ form = [e \in Edits |-> "helper"]
    /\ round = 0
    /\ build = "pending"
    /\ outcome = [e \in Edits |-> "open"]

Build ==
    /\ build = "pending"
    /\ build' = IF Faulty = {} THEN "passed" ELSE "failed"
    /\ UNCHANGED <<fault, reached, traced, form, round, outcome>>

\* An error in the helper only changes the form. A missing replacement is then named while the edit is written out, and it
\* counts as non-viable after the compiler has rejected it as a probe too.
Next1(e) ==
    CASE form[e] = "helper" -> {IF ReportsHelperErrorAsNonViable THEN "nonViable" ELSE "written"}
      [] form[e] = "probe" -> {"nonViable", "dropped"}
      [] fault[e] \in {"alternative", "context"} ->
            {IF ReportsContextErrorAsNonViable THEN "nonViable" ELSE "probe", "dropped"}
      [] OTHER -> {IF ReportsRepeatedErrorAsNonViable THEN "nonViable" ELSE "dropped"}

\* The compiler can stop before it has named every faulty place.
Repair ==
    /\ build = "failed"
    /\ round < MaxRounds
    /\ \E named \in (SUBSET Faulty) \ {{}} :
        \E next \in [named -> Forms] :
            /\ \A e \in named : next[e] \in Next1(e)
            /\ form' = [e \in Edits |-> IF e \in named THEN next[e] ELSE form[e]]
    /\ round' = round + 1
    /\ build' = "pending"
    /\ UNCHANGED <<fault, reached, traced, outcome>>

GiveUp ==
    /\ build = "failed"
    /\ round = MaxRounds
    /\ build' = "abandoned"
    /\ UNCHANGED <<fault, reached, traced, form, round, outcome>>

Finish ==
    /\ build \in {"passed", "abandoned"}
    /\ build' = "done"
    /\ outcome' = [e \in Edits |->
        IF build = "abandoned"
        THEN IF ForgetsEditsAtTheLimit /\ e \notin Emitted THEN "open" ELSE "source"
        ELSE CASE form[e] = "nonViable" -> "non-viable"
               [] form[e] \in {"dropped", "probe"} -> "source"
               [] e \in Observed -> "replayed"
               \* Without any event, nothing shows that a missing one means something. The replay does not activate the edit
               \* then, and it goes on to a build of its own.
               [] Observed \cap Switched = {} /\ ~TrustsAnEmptyTrace -> "source"
               [] OTHER -> "unreached"]
    /\ UNCHANGED <<fault, reached, traced, form, round>>

Stutter == build = "done" /\ UNCHANGED vars

Next == Build \/ Repair \/ GiveUp \/ Finish \/ Stutter

Spec == Init /\ [][Next]_vars /\ WF_vars(Build \/ Repair \/ GiveUp \/ Finish)

EveryEditGetsAnOutcome == build = "done" => \A e \in Edits : outcome[e] /= "open"

NonViableOnlyForRejectedAlternatives ==
    \A e \in Edits : outcome[e] = "non-viable" => fault[e] = "alternative"

SharedVerdictsComeFromACompiledBuild ==
    \A e \in Edits : outcome[e] \in {"replayed", "unreached"} => ~Rejected(e)

UnreachedOnlyWithoutReachability ==
    \A e \in Edits : outcome[e] = "unreached" => e \notin reached

Terminates == <>(build = "done")

\* The edits are interchangeable. Only for configurations without a temporal property.
Interchangeable == Permutations(Edits)

====
