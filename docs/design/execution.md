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

The control run records which sites were reached, and for switched sites also whether an alternative would have given a different value. Generic arithmetic and comparison helpers check differences only on standard integers. An unknown specialization disqualifies the whole site from this optimization. A short-circuit helper records reachability before the right operand can throw. Dropping a possibly effectful left operand switches the written expression before evaluating it. The default profile skips replay for input gaps certified by these observations. An unreached edit ends as `unreached` without a replay. `--conventional` and `--audit` replay it anyway. A missing event is evidence only if the processes that run the code pass on their events. The default therefore evaluates every edit when the control run reached no site at all, or when a UI test file is involved. `--deterministic` vouches for the processes, but not for a UI test file without the trace settings: one that did not compile with them, or that uses `XCUIApplication` without a `launch()` call the bridge can change, such as `app?.launch()` or `activate()`. A suite where only a part of the code runs in child processes without the settings is not detected; use `--conventional` there.

## Alternatives considered

Per-mutant SwiftPM and Xcode builds provide straightforward source fidelity and a reference for differential checks. In-process test switching could remove runner startup latency but would require framework-specific state resets across both XCTest and Swift Testing. A batch of source schemata with independent test processes preserves process isolation and amortizes compilation. The hybrid design keeps exact source builds available when shared instrumentation is inapplicable.

## Acceptance and implementation order

1. Validate SwiftSyntax byte locations, operator discovery, conservative routing, comments, and stable identity.
2. Validate workspace isolation, baseline controls, deadlines, activation, restoration, and reconciliation with source builds.
3. Validate PR selection, checkpoint compatibility, sharding, reviewable suggestions, and report schemas and exit codes.
4. Run SwiftPM end-to-end fixtures for XCTest and Swift Testing, test the Xcode runner, and benchmark matched candidates and verdicts with separate timing for the source route and the shared route. Record unsupported cases and benchmark limits in the README.
