# Migrate Swift mutation testing to targeted-mutation-swift

Start with SwiftPM pull requests where you want change-level findings and concrete tests for missing inputs or assertions. Keep your current mutation gate active during the comparison. A successful pilot covers the tests, file scope, findings, and artifacts your pipeline relies on.

## Translate your existing workflow

| Current tool | What to check in TMT |
| --- | --- |
| [Muter](https://github.com/muter-mutation-testing/muter#configuration-options) | Recreate source exclusions with project-relative `--include` and `--exclude` globs. Muter matches its `exclude` values as substrings. Translate `excludeCalls` with a rule filter or targeted `// tmt:ignore` comments. Custom test executables and arguments require a supported SwiftPM or Xcode command path. |
| [MutantKit 1.3.2](https://github.com/juntaki/mutantkit/tree/v1.3.2) | Reconcile the operator profile with TMT's `--full` catalogue. Compare exact edits and the test that failed. Keep separate counts for MutantKit's coverage and verification outcomes when reviewing its tested and effective scores. TMT reports gaps and incomplete verdicts directly. |
| [SwiftMutator](https://github.com/Joseph-Cursio/SwiftMutator) | Inventory the operators and exclusions used by your configuration. Use `--checkpoint` and `--resume` for the same snapshot, `--replay-survivors` to recheck gaps after improving tests, and `--build-cache` for SwiftPM artifacts. Workflows that materialize edits separately or reuse historical verdicts across source changes need their own comparison. |
| [swift-mutation-testing](https://github.com/ericodx/swift-mutation-testing) | Translate operator tiers and scoped suppression into the candidate scope and line directives you intend. Update report consumers to JSON, JSONL, or SARIF. Teams using Stryker/Sonar outputs or parallel simulator pools should qualify those integrations separately. |

## Compare on your own project

1. Start from the same revision and toolchain, with identical test filters, platform, scheme, and destination as your existing job. Confirm that the unmodified suite passes in both tools.
2. List TMT candidates with `--full` and your chosen file filters. Match by relative file, source position, original text, and replacement text. Record unmatched edits on both sides before comparing results. Candidate IDs are internal to each tool.
3. Run exact source edits with `--full --source-only` on the matching candidates. Compare named test failures, survivors, timeouts, and unbuildable variants individually. A script can extract these from the JSON report. Review differences in test selection and timeout semantics before carrying over any existing score gate.
4. For SwiftPM, repeat the sample with `--full --audit` to check shared execution against the source edit. Xcode runs source edits. Validate your own UI tests, simulator settings, and device dependencies if your current gate uses them.
5. Once the pilot agrees on the edits that matter to your team, add a TMT baseline and use the exit codes documented in the [README](../README.md). Treat exit 2 as an actionable, completed run with gaps and exit 3 as incomplete. Validate JSON consumers or SARIF upload and CI failure behavior on a known kill, a survivor, and an incomplete result before switching the gate.

```sh
# Use the same --include, --exclude, and --filter options across the pilot.
targeted-mutation-swift list . --full --format json --out tmt-list.json

targeted-mutation-swift analyze . --full --source-only \
  --candidate "$CandidateID" --format json --out tmt-source.json

targeted-mutation-swift analyze . --full --audit \
  --candidate "$CandidateID" --format json --out tmt-audit.json
```

TMT's default catalogue is focused on comparisons. The full catalogue, contextual matching, and coverage conditions can produce a different number of candidates from a previous tool. Its reports help identify what to test next, including integer boundaries and changes that reached tests without causing an assertion failure. Compare candidate-level evidence before comparing aggregate rates.

The repository includes a SwiftPM fixture with XCTest and Swift Testing, an Xcode host XCTest fixture, and a matched-edit benchmark for MutantKit. These fixtures cover a small part of a production test matrix. In particular, qualify iOS UI execution, Simulator lifecycle, physical devices, and existing report integrations in the project that uses them.
