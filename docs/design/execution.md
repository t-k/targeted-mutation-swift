# Execution design

The Swift implementation provides a native CLI for SwiftPM and Xcode projects. Its catalogue uses SwiftSyntax byte ranges. Text, JSON, JSON Lines, and SARIF carry stable mutation IDs, source locations, edits, evidence, and test suggestions. Git changed-line selection, baseline suppression, checkpointing, sharding, inventory controls, and separate incomplete results support CI adoption.

## Execution routes

SwiftPM first builds and runs the unmodified tests. The shared-binary route instruments eligible complete Boolean comparison expressions in one copy of the project. Each variant selects exactly one expression alternative. A control run checks suite agreement with the unmodified build. Replays prove that the selected alternative was entered, and the unselected control records reachability. Conservative runtime evidence and an optional source audit separate assertion gaps, input gaps, and unconfirmed outcomes. Context-sensitive expressions and project configurations, conflicting ranges, rejected shared builds, and failed activation use isolated source execution. Xcode supports both shared-bundle replay (via `build-for-testing`, `test-without-building`, `TEST_RUNNER_TMT_SWIFT_RUN_*`, loopback HTTP trace collection, and automatic `XCUIApplication.launch()` environment forwarding) and isolated source execution with separate derived data, per-run result bundles, and optional auto-cloned Simulator workers (`--workers`).

The isolated route applies exactly one byte-checked edit in a private workspace. Each worker owns its copy and build directory. It restores the original before taking another candidate. SwiftPM separates the build from execution. Workspaces are cleaned after all workers terminate. Deadlines stop the launched process group. Missing tests, changed successful test inventories, unknown failures, and timeouts are incomplete results. A recognized compilation rejection is non-viable.

## Alternatives considered

Per-mutant SwiftPM and Xcode builds provide straightforward source fidelity and a reference for differential checks. In-process test switching could remove runner startup latency but would require framework-specific state resets across both XCTest and Swift Testing. A batch of source schemata with independent test processes preserves process isolation and amortizes compilation. The hybrid design keeps exact source builds available when shared instrumentation is inapplicable.

## Acceptance and implementation order

1. Validate SwiftSyntax byte locations, operator discovery, conservative routing, comments, and stable identity.
2. Validate workspace isolation, baseline controls, deadlines, activation, restoration, and reconciliation with source builds.
3. Validate PR selection, checkpoint compatibility, sharding, reviewable suggestions, and report schemas and exit codes.
4. Run SwiftPM end-to-end fixtures for XCTest and Swift Testing, test the Xcode runner, and benchmark matched candidates and verdicts with separate timing for the source route and the shared route. Record unsupported cases and benchmark limits in the README.
