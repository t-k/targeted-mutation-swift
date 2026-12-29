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
\* The control run can miss events from some processes even when other processes record theirs.
CONSTANTS Edits, MaxRounds, ReportsRepeatedErrorAsNonViable, ReportsHelperErrorAsNonViable,
          ReportsContextErrorAsNonViable, ForgetsEditsAtTheLimit, TrustsAnEmptyTrace

VARIABLES fault, reached, traced, hazard, form, round, build, outcome, sharedVerdict, sourceVerdict

vars == <<fault, reached, traced, hazard, form, round, build, outcome, sharedVerdict, sourceVerdict>>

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
\* A process may miss the mutation even when parent and child reach the same site.
\* Positive runs assume isolation risks are detectable. The negative estimate
\* configuration drops that assumption without giving the decision access to reached.
TrustsPartialTrace == FALSE
MissesHazard == FALSE
AcceptsPartialKill == FALSE
AcceptsPartialTimeout == FALSE
AcceptsEmptyReplay == FALSE
ExtendedVerdicts == FALSE
Conventional == FALSE
Observed == traced \cap Switched
estimatedComplete == Observed /= {} /\ (~hazard \/ MissesHazard)
\* Counterfactual replay results include activation after an empty control run.
Replayable == IF Observed = {} /\ hazard THEN Switched ELSE Observed
Verdicts == IF ExtendedVerdicts THEN {"survived", "killed", "timeout", "unstable"} ELSE {"survived", "killed"}

TypeOK ==
    /\ fault \in [Edits -> Faults]
    /\ reached \in SUBSET Edits
    /\ traced \in SUBSET reached
    /\ hazard \in BOOLEAN
    /\ (~hazard => traced = reached)
    /\ form \in [Edits -> Forms]
    /\ round \in 0..MaxRounds
    /\ build \in {"pending", "failed", "passed", "abandoned", "done"}
    /\ outcome \in [Edits -> Outcomes]
    /\ DOMAIN sharedVerdict = DOMAIN sourceVerdict
    /\ DOMAIN sharedVerdict \subseteq Replayable
    /\ sharedVerdict \in [DOMAIN sharedVerdict -> Verdicts]
    /\ sourceVerdict \in [DOMAIN sourceVerdict -> Verdicts]

Init ==
    /\ fault \in [Edits -> Faults]
    /\ reached \in SUBSET Edits
    /\ traced \in SUBSET reached
    /\ hazard \in BOOLEAN
    /\ (~hazard => traced = reached)
    /\ form = [e \in Edits |-> "helper"]
    /\ round = 0
    /\ build = "pending"
    /\ outcome = [e \in Edits |-> "open"]
    /\ sharedVerdict = [e \in {} |-> "pending"]
    /\ sourceVerdict = [e \in {} |-> "pending"]

Build ==
    /\ build = "pending"
    /\ build' = IF Faulty = {} THEN "passed" ELSE "failed"
    /\ UNCHANGED <<fault, reached, traced, hazard, form, round, outcome, sharedVerdict, sourceVerdict>>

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
    /\ UNCHANGED <<fault, reached, traced, hazard, outcome, sharedVerdict, sourceVerdict>>

GiveUp ==
    /\ build = "failed"
    /\ round = MaxRounds
    /\ build' = "abandoned"
    /\ UNCHANGED <<fault, reached, traced, hazard, form, round, outcome, sharedVerdict, sourceVerdict>>

Finish ==
    /\ build \in {"passed", "abandoned"}
    /\ build' = "done"
    \* The source verdict is the oracle, including when the implementation skips confirmation.
    /\ sharedVerdict' \in [(IF build = "passed" THEN Replayable ELSE {}) -> Verdicts]
    /\ sourceVerdict' \in (IF hazard THEN [DOMAIN sharedVerdict' -> Verdicts] ELSE {sharedVerdict'})
    /\ outcome' = [e \in Edits |->
        IF build = "abandoned"
        THEN IF ForgetsEditsAtTheLimit /\ e \notin Emitted THEN "open" ELSE "source"
        ELSE CASE form[e] = "nonViable" -> "non-viable"
               [] form[e] \in {"dropped", "probe"} -> "source"
               [] e \in Observed ->
                    IF estimatedComplete \/ (AcceptsPartialKill /\ sharedVerdict'[e] = "killed")
                                         \/ (AcceptsPartialTimeout /\ sharedVerdict'[e] = "timeout")
                    THEN "replayed" ELSE "source"
               [] Observed = {} -> IF TrustsAnEmptyTrace THEN "unreached"
                                   ELSE IF AcceptsEmptyReplay /\ e \in Replayable THEN "replayed" ELSE "source"
               [] Conventional \/ (~estimatedComplete /\ ~TrustsPartialTrace) -> "source"
               [] OTHER -> "unreached"]
    /\ UNCHANGED <<fault, reached, traced, hazard, form, round>>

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

FinalVerdict(e) == IF outcome[e] = "source" THEN sourceVerdict[e] ELSE sharedVerdict[e]

ReplayAgreesWithSource ==
    \A e \in DOMAIN sharedVerdict : FinalVerdict(e) = sourceVerdict[e]

Terminates == <>(build = "done")

\* The edits are interchangeable. Only for configurations without a temporal property.
Interchangeable == Permutations(Edits)

====
