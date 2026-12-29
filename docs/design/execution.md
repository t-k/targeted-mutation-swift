# Execution design

The Swift implementation provides a native CLI for SwiftPM and Xcode projects. Its catalogue uses SwiftSyntax byte ranges. Text, JSON, JSON Lines, and SARIF carry stable mutation IDs, source locations, edits, evidence, and test suggestions. Git changed-line selection, baseline suppression, checkpointing, sharding, inventory controls, and separate incomplete results support CI adoption.

## Execution routes

SwiftPM first builds and runs the unmodified tests. The shared-binary route instruments the edits of the default profile and the eligible edits of the full profile in one copy of the project. Each variant selects exactly one expression alternative. A control run checks suite agreement with the unmodified build. Replays prove that the selected alternative was entered, and the unselected control records reachability. Conservative runtime evidence and an optional source audit separate assertion gaps, input gaps, and unconfirmed outcomes. Context-sensitive expressions and project configurations, conflicting ranges, rejected shared builds, and failed activation use isolated source execution. Xcode supports both shared-bundle replay (via `build-for-testing`, `test-without-building`, `TEST_RUNNER_TMT_SWIFT_RUN_*`, loopback HTTP trace collection, and automatic `XCUIApplication.launch()` environment forwarding) and isolated source execution with separate derived data, per-run result bundles, and optional auto-cloned Simulator workers (`--workers`).

The isolated route applies exactly one byte-checked edit in a private workspace. Each worker owns its copy and build directory. It restores the original before taking another candidate. SwiftPM separates the build from execution. Workspaces are cleaned after all workers terminate. Deadlines stop the launched process group. Missing tests, changed successful test inventories, unknown failures, and timeouts are incomplete results. A recognized compilation rejection is non-viable.

## Switching inside one build

A site is a source range whose alternatives share one build. The environment selects one site and one alternative per test process. There are two families of sites:

- **Closed sites** wrap one complete expression in a closure. They need simple operands on one line, and they record integer operands exactly. They cannot be nested.
- **Switched sites** pass each operand once, by value or as an autoclosure, to a generic helper (`additive`, `times`, `ordered`, `and`, `or`, `coalesce`, `extreme`, `steps`), or place the alternatives in a ternary or a statement (`choice`, `flag`, `guardPass`, `earlyExit`, `rethrow`). They can be nested, and they allow `try`, `await`, closures, and several lines.

A run of more than twelve operands joined by `&&` or `||` becomes one statement per operand (`chain`). An edit leaves out one operand or divides the run in two, so the size of the code grows with the number of operands and not with its square. As nested calls, 40 operands took the type checker almost a minute and 70 took more than 8 GB of memory.

The rules for keeping the program unchanged while no variant is selected:

1. Operands run once and in source order. The right side of `&&`, `||`, and `??` runs only when the original operator would run it.
2. For arithmetic, ordering and extrema the helper calls the operator through its protocol (`AdditiveArithmetic`, `BinaryInteger`, `FloatingPoint`, `Comparable`). Where any source file of the project declares a conflicting overload, or a parameter or variable hides `min` or `max`, the original and edited expressions are switched directly. An operand type outside the protocol, such as a string for `+`, makes the helper fail to compile and leads to step 3. An overload in another module can escape detection. Use `--audit` to check these cases against the original operators.
3. A rejected build is repaired from the error positions, in this order: write the site as plain source alternatives, check an alternative that does not compile on its own, exclude the site, exclude the file. An error in a helper says only that the types do not fit the helper, and an error in an alternative can come from the type it shares with the original expression. An edit is `non-viable` only when the compiler rejects it on its own, next to nothing that limits its type. An excluded edit uses the isolated route. At most 20 repair builds run, and each of them settles at least one edit or site.

4. Two alternatives in one build share one type, and leaving out an operand of `??` can change the type that the source would infer. Where no declaration fixes the type, the control run compares the type of the expression with the type that each edit has on its own. An edit with another type uses the isolated route (`inferred-type-differs`).

The runtime is `nonisolated`, so code of any isolation can call it, also in a module whose default isolation is the main actor.

The control run records which sites were reached, and for switched sites also whether an alternative would have given a different value. Generic arithmetic and comparison helpers check differences only on standard integers. An unknown specialization disqualifies the whole site from this optimization. A short-circuit helper records reachability before the right operand can throw. Dropping a possibly effectful left operand switches the written expression before evaluating it. The default profile skips replay for input gaps certified by these observations.

### Trace coverage and source confirmation

In the default mode, a missing event gives an `unreached` verdict only when the control trace appears complete and pruning is enabled. SwiftPM checks the trace directory marker. Xcode obtains events through its trace server. Both require a hit at a known site and inspect local sources, including tests and helpers outside the mutation selection. SwiftPM follows local package paths recursively using each package’s target inventory. A path outside the project snapshot or an unavailable inventory prevents a complete estimate. Xcode checks the scheme’s compiled Swift files and local C, C++, Objective-C and Objective-C++ sources and headers, including files outside the scheme.

Each instrumented file reads its environment on first use. A process launch without `TMT_SWIFT_RUN_*` or an environment change between calls can leave one file visible and another invisible. SwiftParser identifies process types such as `Process`, exit-test macros and calls such as `posix_spawn`, `setenv`, `unsetenv`, `putenv`, `clearenv` and `dlsym`. Swift comments, string contents and unrelated members such as `.system(size:)` do not trigger the check. The UI bridge handles `XCUIApplication` separately. C-family files use a conservative text scan. Unreadable sources prevent a complete estimate.

This estimate assumes that unscanned code preserves trace settings. Remote and binary dependencies, generated code, indirect calls, unknown APIs and code outside the project can violate that assumption. Unused code, shadowed names and C-family comments can cause unnecessary source runs. Use `--source-only` for source evaluation or `--audit` to compare the two routes when these limitations matter.

An empty or partial control trace sends switched edits directly to source evaluation in default and `--conventional` modes. Skipping shared replay avoids building extra workers for a result that cannot settle a kill, survivor, timeout or unstable run. Activating an edit in the parent alone can hide a child failure or make a comparison between parent and child fail spuriously. Only the source verdict enters the checkpoint or justifies `--skip-siblings`. A passing edit remains a `source-survivor` because missing inputs can invalidate gap diagnoses. An unobserved site also carries a reachability caveat.

`--audit` retains both routes and reports disagreements. An incomplete trace cannot supply a definitive gap diagnosis or list of reaching tests. `--deterministic` declares repeatable execution and trace inheritance, so a usable trace can support pruning even without hits. A missing UI bridge still requires source evaluation, for example when the bridge fails to compile or cannot rewrite `app?.launch()` or `activate()`.

A TMT timeout retains its timeout policy. Signal 9 and exit status 137 take precedence over test and compiler diagnostics. For an unfinished run without a named failure, explicit runner or kernel termination lines also take precedence over a runtime trap. Completed failures and verified Xcode results remain valid even when their logs mention SIGKILL. Unconfirmed shared runs fall back to source. An externally killed source build yields `build-error`, and incomplete results stay out of the checkpoint.

## Alternatives considered

Per-mutant SwiftPM and Xcode builds provide straightforward source fidelity and a reference for differential checks. In-process test switching could remove runner startup latency but would require framework-specific state resets across both XCTest and Swift Testing. A batch of source schemata with independent test processes preserves process isolation and amortizes compilation. The hybrid design keeps exact source builds available when shared instrumentation is inapplicable.

## Acceptance and implementation order

1. Validate SwiftSyntax byte locations, operator discovery, conservative routing, comments, and stable identity.
2. Validate workspace isolation, baseline controls, deadlines, activation, restoration, and reconciliation with source builds.
3. Validate PR selection, checkpoint compatibility, sharding, reviewable suggestions, and report schemas and exit codes.
4. Run SwiftPM end-to-end fixtures for XCTest and Swift Testing, test the Xcode runner, and benchmark matched candidates and verdicts with separate timing for the source route and the shared route. Record unsupported cases and benchmark limits in the README.
