# Changelog

## [0.11.0] - 2026-12-29

### Changed

- **Trace completeness & subprocess/env hazard detection**: Separated process-launch / environment-mutation hazard scanning (powered by `SwiftParser`, excluding comments, strings, member `.system(...)`, and bridged `XCUIApplication`) from package target count. When subprocess/env hazards are present (including empty or partial control traces and `--conventional`), candidates fall back directly to source evaluation and record `source-survivor` rather than risking false `killed` or false `unreached`.
- **SIGKILL / OOM classification**: Prioritized actual `SIGKILL` (signal 9) and exit code `137` over log-text heuristics in both test runs and source builds (`build-error` instead of `non-viable`), while preventing normal test assertions containing `SIGKILL` from being downgraded to `unconfirmed`.
- **Shared-build repair & concurrency**: Iterated file-exclusion shared-build repair (up to 20 passes) to recover from cascading downstream module errors; bounded concurrent build permits with interrupt rechecks; updated ETA when candidates move from shared replay to source fallback.
- **Output path protection**: Rejects output collisions with existing workspace `.swift` source files, `--build-cache`, auto-detected config files, and hardlinks/symlinks before execution begins. Note: passing the same file to `--replay-survivors` and `--json-out` is now rejected.
- **Checkpoint sibling revalidation**: `--report-only` now revalidates sibling-skip evidence against the current baseline and preserves legacy IDs.

### Verification

- Added TLA+ models (`BuildPermits`, `SharedBuildRepair`, `FileExclusion`; 11 positive + 14 negative configs) and PICT combinatorial suites (5 tables, 125 rows).

## [0.10.0] - 2026-12-24

### Added

- The default `targeted` profile now also checks logic (`logical-operator`, `logical-operand`, `remove-not`, parts of `condition-negation` and `boolean-literal`), arithmetic (`arithmetic-operator`), `min`/`max` and sort order (`extreme-swap`, `sort-order`), collections (`sequence-end`, `quantifier-swap`, `range-boundary`), optionals (`null-fallback`, `optional-empty`), early exits (`guard-outcome`), and error handling (`catch-path`). Exchanges that certainly give the same result, such as `x * 1` to `x / 1`, are not listed.
- All these edits are switched at run time inside one shared build. They can be nested and can contain `try`, `await`, closures, and several lines. When the compiler rejects an alternative, only that alternative leaves the shared build. It counts as `non-viable` only after the compiler has also rejected it on its own.
- `--list-rules` prints every rule with its profile, group, and an example.

### Changed

- **A default run reports more gaps than before.** To keep the former scope, pass `--rule comparison-boundary --rule comparison-negation --rule integer-threshold --rule comparison-margin`, or set the same list as `rule` in `tmt.toml`.
- Edits in code that the baseline run did not reach are reported as `unreached` without a replay. The default profile also skips replays for input gaps proven by the recorded operands. Before, this needed `--deterministic`. Pass `--conventional` to replay them, for example when tests start child processes that do not inherit the environment. `--audit` still replays them. If the baseline run reached none of the edits, nothing is skipped and the run prints a warning, unless `--deterministic` vouches for the child processes.
- Some edits have a more specific rule name, and `nil-coalescing-fallback` is now `null-fallback`. The former names keep working in `tmt:ignore` directives, baselines, `--rule`, and `--exclude-rule`. IDs of renamed edits change; a baseline with the former IDs is migrated when it is written again.
- A checkpoint from an earlier version does not match and has to be started again.

### Fixed

- A default run with `--write-baseline` keeps entries of rules that the default profile covers only in part.
- Edits in `#if` conditions are not listed. They could not compile.
- The instrumented code compiles in modules whose default isolation is the main actor, also inside `nonisolated` functions.
- `--audit --deterministic` runs the edits that the observations would settle, so the audit compares two real runs.
