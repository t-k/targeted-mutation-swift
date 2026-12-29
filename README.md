# targeted-mutation-swift

[![CI](https://github.com/t-k/targeted-mutation-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/t-k/targeted-mutation-swift/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![Swift 6.0+](https://img.shields.io/badge/swift-6.0%2B-orange.svg)](Package.swift)

**Targeted mutation testing for Swift (`targeted-mutation-swift`)**: finds the boundary inputs and assertions your XCTest and Swift Testing suites miss—across SwiftPM packages and Xcode projects.

> Other languages: [Rust](https://github.com/t-k/targeted-mutation) · [JavaScript and TypeScript](https://github.com/t-k/targeted-mutation-ts) · [Go](https://github.com/t-k/targeted-mutation-go) · [Kotlin](https://github.com/t-k/targeted-mutation-kotlin) · [F\* and Pulse](https://github.com/t-k/targeted-mutation-fstar) · [Python](https://github.com/t-k/targeted-mutation-python) · [C](https://github.com/t-k/targeted-mutation-c)

---

## Why Targeted Mutation Testing?

Conventional mutation testing tools mutate syntax blindly (`>=` → `>`), rebuild the project once per mutant, re-run tests in the dark, and leave you with raw `survived` verdicts to diagnose by hand.

`targeted-mutation-swift` separates *what was not reached*, *what lacked a boundary input*, and *what ran with a flipped outcome without failing an assertion*:

![Classic Mutation Testing vs. Targeted Mutation Testing](docs/images/classic-vs-targeted.svg)

| Capability | Conventional Swift mutation testing | `targeted-mutation-swift` |
| --- | --- | --- |
| **Boundary & threshold gaps** | Operator swaps only (`>=` → `>`) | Swaps boundaries (`>=` → `>`), negates comparisons (`>=` → `<`), and shifts integer thresholds (`18` → `17`, `19`) with observed operand bucket checks |
| **Survivor diagnosis (RIPR)** | Single `survived` bucket | Separates **`input-gap`**, **`assertion-gap`**, **`source-survivor`**, and **`unreached`** |
| **Actionable test guidance** | Manual inspection | Emits concrete `XCTAssertTrue` / `XCTAssertFalse` calls for eligible integer boundaries and distinguishing input hints for logical, ternary, condition, and `??` edits |
| **SwiftPM execution cost** | Full rebuild per mutant (`O(M)` builds) | Compiles comparisons, logic, arithmetic, `min`/`max`, ranges, optionals, guards, and catch paths into **one shared test bundle**, replays `.xctest` bundles directly, deduplicates identical byte edits (`reusedFrom`), and caches validated baseline build artifacts (`--build-cache`) |
| **Fallback & verification** | Single execution strategy | Automatically routes unsupported contexts and Apple-specific edits to isolated source builds, with `--audit` to cross-check shared verdicts against exact source builds |
| **PR & CI ergonomics** | Changed-line filtering only | Git diff scoping (`--since`), inverse hunk reversion (`--undo-changes`), survivor-only reruns (`--replay-survivors`), stable baselines, deterministic sharding, crash-safe checkpoints, and SARIF 2.1.0 |

---

## Quick Start

### Install

#### Prebuilt binaries & Mint (fastest)

Tagged releases publish prebuilt binaries for macOS (`arm64`) and Linux (`x86_64`, statically linked Swift stdlib), a Homebrew formula (`targeted-mutation-swift.rb`), a SwiftPM Artifact Bundle (`targeted-mutation-swift.artifactbundle.zip`), and a standalone `.binaryTarget` plugin package (`targeted-mutation-swift-plugin-<tag>.tar.gz`) on [GitHub Releases](https://github.com/t-k/targeted-mutation-swift/releases):

```sh
# Download and install a prebuilt release tarball (example: macOS arm64; Linux arm64 builds from source below)
TAG="v0.11.0"
curl -fsSL "https://github.com/t-k/targeted-mutation-swift/releases/download/${TAG}/targeted-mutation-swift-${TAG}-macos-arm64.tar.gz" \
  | tar -xz -C ~/.local/bin targeted-mutation-swift
targeted-mutation-swift --version

# Or install via Mint
mint install t-k/targeted-mutation-swift
```

#### SwiftPM Command Plugin

Add this repository to your `Package.swift` dependencies (or unpack the release `targeted-mutation-swift-plugin-<tag>.tar.gz` package, which wraps `targeted-mutation-swift.artifactbundle.zip` in a `.binaryTarget` so `swift-syntax` is never built), then invoke with `--disable-sandbox` (required because the tool runs `swift build` / `swift test` in an isolated temporary workspace):

```sh
swift package --disable-sandbox tmt analyze .
swift package --disable-sandbox tmt list .
```

- **Plugin exit codes vs. direct CLI (CI note):** SwiftPM converts any non-zero command plugin failure into exit status `1` (the plugin still prints the underlying CLI exit status, e.g. `status 2 (a gate failed: gaps, unreached edits, or score)` or `status 3 (incomplete campaign, or nothing was judged)`). In CI workflows that distinguish exit `0` / `1` / `2` / `3`, invoke the prebuilt `targeted-mutation-swift` binary directly instead of `swift package tmt`.

#### Build from source

Build with a Swift 6 toolchain (macOS 13+ or Linux). The package resolves `swift-syntax` (`600.0.0..<603.0.0`):

```sh
swift build -c release
mkdir -p ~/.local/bin
install -m 755 "$(swift build -c release --show-bin-path)/targeted-mutation-swift" ~/.local/bin/
targeted-mutation-swift --version
```

- **Toolchain selection:** On macOS, SwiftPM analysis uses `/usr/bin/swift` (the active Xcode toolchain) by default, and Xcode analysis uses `xcrun xcodebuild` and `xcresulttool get test-results`. On Linux, SwiftPM analysis uses `swift` from `PATH`. Override the SwiftPM driver at any time with `--swift <PATH>` or `TMT_SWIFT_DRIVER`.
- **Security note:** `targeted-mutation-swift` snapshots your workspace into a private temporary directory (`0700`) and builds and executes your project's tests and build plugins there. Run it only on code you trust. Note that a mutation can disable endpoint overrides or conditional guards and cause test code to attempt connections to real external services instead of local fakes; always run mutation tests with dummy/non-production credentials and isolate external network access where possible.

### Catching missing boundaries and weak assertions

Suppose `Sources/Demo/Eligibility.swift` defines two threshold checks:

```swift
public func isEligible(_ age: Int) -> Bool {
    return age >= 18
}

public func hasDiscount(_ total: Int) -> Bool {
    return total >= 5000
}
```

And `Tests/DemoTests/EligibilityTests.swift` exercises interior values on `isEligible` while calling `hasDiscount` without asserting its return value:

```swift
import Demo
import XCTest

final class EligibilityTests: XCTestCase {
    func testEligibility() {
        XCTAssertFalse(isEligible(16))
        XCTAssertTrue(isEligible(21))
        _ = hasDiscount(5000)
    }
}
```

Run `targeted-mutation-swift`:

```text
$ targeted-mutation-swift analyze . --assume-standard-integer-operators
Sources/Demo/Eligibility.swift:2:16 input-gap [replayed] comparison-boundary >= → > [2db946a56ba7af4afcb79d3cb51a2087]
  No baseline test exercised the distinguishing integer input.
  Suggested test  XCTAssertTrue(isEligible(18))
Sources/Demo/Eligibility.swift:2:19 input-gap [replayed] integer-threshold 18 → 17 [6fb8b6acef14ce2e9b13955d03dfabbf]
  No baseline test exercised the distinguishing integer input.
  Suggested test  XCTAssertFalse(isEligible(17))
Sources/Demo/Eligibility.swift:2:19 input-gap [replayed] integer-threshold 18 → 19 [4a6cb8fdda7cdbbee25888949db65433]
  No baseline test exercised the distinguishing integer input.
  Suggested test  XCTAssertTrue(isEligible(18))
Sources/Demo/Eligibility.swift:6:18 assertion-gap [replayed] comparison-boundary >= → > [5e18b70ecefc71c71b547afbda4f08ba]
  The instrumented comparison observed only true on the baseline and only false after mutation. In xctest:-[DemoTests.EligibilityTests testEligibility], assert the affected output.
  Suggested test  XCTAssertTrue(hasDiscount(5000))
Sources/Demo/Eligibility.swift:6:18 assertion-gap [replayed] comparison-negation >= → < [c0c8374c07bdedc794810e903fd9af66]
  The instrumented comparison observed only true on the baseline and only false after mutation. In xctest:-[DemoTests.EligibilityTests testEligibility], assert the affected output.
Sources/Demo/Eligibility.swift:6:21 input-gap [replayed] integer-threshold 5000 → 4999 [c06745c8a1b0a4735fec4f430af3db9a]
  No baseline test exercised the distinguishing integer input.
  Suggested test  XCTAssertFalse(hasDiscount(4999))
Sources/Demo/Eligibility.swift:6:21 assertion-gap [replayed] integer-threshold 5000 → 5001 [f2b555fe4ab0f2a54700cc9ac208544c]
  The instrumented comparison observed only true on the baseline and only false after mutation. In xctest:-[DemoTests.EligibilityTests testEligibility], assert the affected output.
  Suggested test  XCTAssertTrue(hasDiscount(5000))
8 candidates in 9.870s  assertion-gap=3 input-gap=4 killed=1  score 12.5%
Remaining gaps 7
Builds 2, binary replays 8, source runs 0, resumed 0
Accumulated phase time  baseline-build 5.717s (1)  baseline-test 0.765s (1)  direct-validation 0.067s (1)  discovery 0.538s (1)  shared-build 1.471s (1)  shared-control-test 0.742s (1)  shared-prepare 0.000s (1)  shared-replay 0.563s (8)  snapshot 0.003s (1)
$ echo $?
2
```

Add the suggested boundary and output assertions:

```swift
func testEligibility() {
    XCTAssertFalse(isEligible(17))
    XCTAssertTrue(isEligible(18))
    XCTAssertFalse(hasDiscount(4999))
    XCTAssertTrue(hasDiscount(5000))
}
```

Re-run to verify all 8 candidates are killed in 2 builds (baseline + shared bundle):

```text
$ targeted-mutation-swift analyze . --assume-standard-integer-operators
8 candidates in 10.048s  killed=8  score 100.0%
Remaining gaps 0
Builds 2, binary replays 8, source runs 0, resumed 0
Accumulated phase time  baseline-build 5.608s (1)  baseline-test 0.772s (1)  direct-validation 0.068s (1)  discovery 0.373s (1)  shared-build 1.475s (1)  shared-control-test 0.745s (1)  shared-prepare 0.000s (1)  shared-replay 1.001s (8)  snapshot 0.002s (1)
$ echo $?
0
```

---

## Understanding Findings & Mutation Catalogue

### Verdicts

| Status | Category | Meaning |
| --- | --- | --- |
| `input-gap` | Gap (exit `2`) | Recorded integer inputs never hit the exact value separating the mutated comparison, threshold, or variable-RHS margin from the original (includes nearest observed values when available). |
| `assertion-gap` | Gap (exit `2`) | Replay diverged from the original comparison outcome or changed the observed set of Boolean outcomes, yet every selected test still passed. |
| `source-survivor` | Gap (exit `2`) | Every selected test passed after applying the edit (without narrower operand or Boolean divergence evidence). |
| `unreached` | Not a gap (exit `2` only with `--fail-on-unreached`) | The control trace recorded no hit at this site, so TMT skipped the edit. Use `--conventional` to disable pruning. Still listed in reports, written to baselines, and replayed by `--replay-survivors`, but excluded from gap counts and the mutation score. If nothing was killed and nothing is a gap, the run exits `3`. |
| `killed` | Distinguished | At least one named test from the baseline inventory failed (preserving the baseline inventory), or a started test suite terminated with a Swift runtime trap (`SIGTRAP`/`SIGILL`/`SIGABRT`/`Fatal error:`). |
| `non-viable` | Distinguished | The Swift compiler rejected the edited source or its callers within the project during isolated SwiftPM or Xcode compilation. Not counted in the mutation score, and it shows nothing about the tests: if every evaluated edit is `non-viable` (possible with a small `--since` diff), the run exits `3`, where earlier versions exited `0`. |
| `suppressed` | Suppressed | Silenced by an inline `// tmt:ignore` / `// tmt:ignore[rule1, rule2]` directive or a `--baseline` file (does not trigger exit `2`). |
| `timeout`, `unstable`, `build-error`, `error`, `audit-disagreement` | Incomplete (exit `3`) | Execution timed out, test inventory drifted from baseline, an unattributed build/runner failure occurred, or `--audit` disagreed on distinguishing outcome or failing tests. |

**Reviewing generated suggestions:** Concrete `XCTAssertTrue` / `XCTAssertFalse` calls are synthesized for single-expression top-level `Int -> Bool` functions, and distinguishing case hints are generated syntactically for logical operators (`&&` / `||`, including `!c.isEmpty && c.allSatisfy(...)`), ternary branches and swaps, forced conditions, `??` fallbacks, and `allSatisfy` → `contains`. Always check syntactic suggestions against the intended domain contract. For `assertion-gap` findings, the report names the exact test when a single test was selected.

### Mutation Catalogue

Print every rule with its profile, group, and an example with `targeted-mutation-swift --list-rules`.

#### Default profile (`targeted`)

Common mistakes with a high chance of showing a real gap. They are switched at run time inside one shared build, and edits in code that no test reaches cost no test run. Probes can also settle input gaps without replay when the recorded values and evaluation order prove the edit made no difference. A differing value alone never proves that a test would fail. An edit that Swift cannot switch safely gets its own source build (see [Hybrid replay pipeline](#hybrid-replay-pipeline)):

| Group | Rule | Edit | Example |
| --- | --- | --- | --- |
| Comparison | `comparison-boundary` | `<` ↔ `<=`, `>` ↔ `>=` | `age >= 18` → `age > 18` |
| Comparison | `comparison-negation` | `<` ↔ `>=`, `<=` ↔ `>`, `==` ↔ `!=` (also `== nil` ↔ `!= nil`) | `user == nil` → `user != nil` |
| Comparison | `integer-threshold` | Shifts decimal integer RHS by `-1` and `+1` (overflow-checked) | `age >= 18` → `age >= 17`, `age >= 19` |
| Comparison | `comparison-margin` | Shifts pure variable RHS by `-1` and `+1` on ordered comparisons | `age >= minAge` → `age >= (minAge - 1)`, `age >= (minAge + 1)` |
| Logical | `logical-operator`, `logical-operand` | `&&` ↔ `\|\|`, and dropping either operand | `a && b` → `a \|\| b`, `a`, `b` |
| Logical | `remove-not` | Drops `!` | `!ready` → `ready` |
| Logical | `condition-negation` † | Negates `guard` conditions and `isEmpty` checks | `xs.isEmpty` → `!xs.isEmpty` |
| Logical | `boolean-literal` † | Flips a returned `true` / `false` | `return true` → `return false` |
| Arithmetic | `arithmetic-operator` † | `+` ↔ `-`, `*` ↔ `/`, `%` → `/` | `price * count` → `price / count` |
| Order | `extreme-swap` | `min` ↔ `max` (functions and methods) | `min(a, b)` → `max(a, b)` |
| Order | `sort-order` | Reverses a sort | `xs.sorted()` → `xs.sorted(by: >)` |
| Collection | `quantifier-swap` | `allSatisfy` ↔ `contains(where:)` | `xs.allSatisfy(f)` → `xs.contains(where: f)` |
| Collection | `sequence-end` | `first` ↔ `last`, `prefix` ↔ `suffix`, `dropFirst` ↔ `dropLast` | `xs.first` → `xs.last` |
| Collection | `range-boundary` † | `..<` ↔ `...` in loops and slices | `for i in 0..<n` → `for i in 0...n` |
| Optional | `null-fallback` | Always uses the fallback of `??`, or removes the fallback | `name ?? "?"` → `"?"`, `name!` |
| Optional | `optional-empty` | Returns `nil` from a function with an optional result | `return x` → `return nil` |
| Guard | `guard-outcome` † | Skips an early exit | `guard ok else { return }` → `guard true else { return }` |
| Error | `catch-path` | Rethrows instead of handling the error | `catch { return d }` → `catch { throw error }` |

† The default profile has part of this rule. `--full` adds the other edits.

Exchanges that certainly give the same result (`x * 1` ↔ `x / 1`, and `x + 0` ↔ `x - 0` where `x` is declared as a standard integer) and string or array `+` recognized from the syntax are not listed. `x + 0.0` stays in the list because `-0.0 + 0.0` is `0.0`, and `0 * x` because `0 / x` stops the program when an integer `x` is zero.

To check comparisons only, name the four comparison rules (or set `rule = [...]` in `tmt.toml`):

```sh
targeted-mutation-swift analyze . \
  --rule comparison-boundary --rule comparison-negation \
  --rule integer-threshold --rule comparison-margin
```

Use `--exclude-rule` to drop single rules, for example `--exclude-rule arithmetic-operator`. Candidate IDs do not depend on the profile, so an ID from a default run also works with `--full`.

**Former rule names:** Some edits that `--full` used to list under another rule now have a more specific name: `nil-coalescing-fallback` is now `null-fallback`; `min`/`max`, `first`/`last`, and `allSatisfy` left `method-alternative`; `nil` results left `return-value`; and skipped early exits left `empty-block` and `condition-constant`. The former names keep working in `tmt:ignore` directives, baselines, `--rule`, and `--exclude-rule`. Without `--full`, `--rule` with a former name selects only the edits that moved to a default rule.

#### Full profile (`--full`)

Includes everything in the default profile plus comprehensive syntactic, value, control-flow, and Apple-platform rules:

| Family | Rules | What it mutates |
| --- | --- | --- |
| **Comparisons & conditions** | `comparison-operator`, `comparison-constant`, `condition-constant`, `condition-negation` | Additional `<`/`<=`/`>`/`>=`/`==`/`!=` alternatives on ordered comparisons (`==`/`!=` operator flips come from `comparison-negation`), replacing comparisons and `if`/`while`/`guard` conditions with `true`/`false`, and negating condition expressions (`!(cond)`) |
| **Arithmetic, bitwise & assignment** | `arithmetic-operator`, `compound-assignment`, `unary-sign`, `remove-bitwise-not` | `+`, `-`, `*`, `/`, `%` (routing literal `/ 0` and `% 0` replacements to isolated source builds), wrapping `&+`/`&-`/`&*`, bitwise `&`/`\|`/`^`, shifts `<<`/`>>`, compound assignments (`+=` → `-=`, `*=`, `=`, etc.), unary `+` ↔ `-`, and `~x` → `(x)` |
| **Booleans & logic** | `logical-operator`, `logical-operand`, `boolean-literal`, `boolean-value`, `remove-not` | `&&` ↔ `\|\|`, dropping either operand of `&&`/`\|\|`, flipping `true` ↔ `false`, forcing typed or inferred Boolean initializers (including parenthesized expressions, `===`/`!==`, and `Bool?` boolean expressions) to `true`/`false`, and `!x` → `(x)` |
| **Optionals & ternaries** | `nil-coalescing`, `optional-force`, `remove-force-unwrap`, `ternary-branch`, `ternary-swap` | Keeping the LHS of `??` (including each link in chained `a ?? b ?? c`), `?` → `!` on optional chains, removing `!` force unwraps, fixing ternaries to either branch, and swapping branches of simple, compound, and nested ternaries |
| **Literals, collections & returns** | `integer-literal`, `float-literal`, `string-empty`, `empty-array`, `remove-array-element`, `empty-dictionary`, `return-value`, `range-boundary` | Integer literals → `0`/`1`, float literals → `0.0`/`1.0`, non-empty strings → `""`, non-empty arrays → `[]` plus single-element removal on 2–8 element arrays, non-empty dictionaries → `[:]`, `...` ↔ `..<`, and neutral return replacements (`true`/`false`, `""` for `String`/`Substring`, `0`/`1`/`-1` for signed numbers/`Double`/`Float`/`CGFloat`, `0`/`1` for unsigned integers, `nil` for optionals, `[]` for `Array`/`Set`, `[:]` for `Dictionary`) across functions, getters, subscripts, and closures |
| **Methods & control flow** | `method-alternative`, `remove-call`, `empty-block`, `remove-else`, `loop-control` | `floor` ↔ `ceil`, `starts` → `contains`, `hasPrefix` ↔ `hasSuffix`/`contains`, `filter` → `map`, `map` ↔ `compactMap`; removing void calls and discarded `_ = ...` expressions (preserving `super.init`/`self.init` and trap calls); emptying `if`/`while`/`for`/`defer`/void-function blocks; deleting `else` branches; and swapping unlabeled `break` ↔ `continue` |

#### Apple-specific rules (included in `--full`, evaluated via isolated source builds)

| Rule | Target pattern & safety guards |
| --- | --- |
| `apple-continuation-resume-removal` | Replaces `continuation.resume(...)` with `()` on explicitly typed `CheckedContinuation` / `UnsafeContinuation` parameters, locals, and `self` properties (including optionals), or on inferred `withChecked*`/`withUnsafe*` continuation closure parameters when another unshadowed `resume` exists on that parameter (e.g., in a sibling branch). Hanging tests surface as `timeout`. |
| `apple-post-await-cancellation-guard-removal` | Replaces `guard !Task.isCancelled else { return }` immediately following a statement containing `await` with `()`. |
| `apple-required-decode-introduction` | Replaces `decoder.decodeIfPresent(T.self, forKey: k) ?? fallback` with required `decoder.decode(T.self, forKey: k)`. |
| `apple-foreground-event-replacement` | Swaps `UIApplication.didBecomeActiveNotification` ↔ `UIApplication.willEnterForegroundNotification`. |
| `apple-task-id-removal` | Removes the `id:` argument from SwiftUI `.task(id: ...)` modifiers so task re-triggering on state changes goes untested if unasserted. |
| `apple-accessibility-label-removal` | Removes `.accessibilityLabel(...)` (including the `isEnabled:` overload) from view modifier chains. |
| `apple-hit-area-shape-removal` | Removes `.contentShape(Rectangle())` applied directly to a SwiftUI `Button` chain or inside its label hierarchy. |

---

## Workflows

### Focus, inspect, and replay survivors

Preview candidates without compiling, narrow to specific files or lines, and re-run only surviving gaps while iterating on tests:

```sh
# List candidates on specific lines without building
targeted-mutation-swift list . --full --lines Sources/Pricing.swift:12-28

# Analyze a slice with live stderr progress and save findings as JSONL
targeted-mutation-swift analyze . --full --lines Sources/Pricing.swift:12-28 \
  --progress --format jsonl --out before.jsonl

# Replay a single candidate by ID
targeted-mutation-swift analyze . --full --candidate CANDIDATE_ID

# After strengthening tests, re-evaluate only previous gaps (input-gap, assertion-gap, source-survivor) and unreached edits
targeted-mutation-swift analyze . --replay-survivors before.jsonl --progress
```

- **Line & file scoping:** Repeat `--lines` with `FILE`, `FILE:LINE`, or `FILE:START-END` relative to the project (unknown files, out-of-range line numbers, and files outside mutation scope fail fast with exit `1`). Repeat `--include` and `--exclude` with project-relative paths or globs (`*`, `**`, `?`); when an argument matches an existing file or directory in the project, it is matched literally (exact file or directory subtree) instead of expanding glob metacharacters. If explicit `--include` patterns match zero Swift source files in scope, the command fails fast with exit `1` regardless of `--fail-on-empty` (while legitimate empty scopes such as `--since` empty diffs or `--exclude` remain exit `0` unless `--fail-on-empty` is set). Unknown `--rule` / `--exclude-rule` names fail fast with spelling suggestions. Pass `--fail-on-empty` (or `fail_on_empty = true` in config) in CI to fail with exit `1` when no candidates are selected. SwiftPM source discovery uses `swift package describe --type json` in an isolated temporary scratch path (so it never contends with a parent SwiftPM `.build` lock); explicit `--include` globs can also opt test targets into mutation. Use `--workspace-root` when the package references local path dependencies in an enclosing directory.
- **Survivor replay:** `--replay-survivors` accepts schema 1 JSON or JSONL reports, searches the full catalogue automatically, and composes with `--lines`, `--rule`, and `--shard`. Empty survivor sets run zero builds; stale candidate IDs fail before building with each stale candidate's original file, line, rule, and edit (pass `--allow-stale-survivors` to skip stale entries and evaluate the remaining valid candidates). Pass the original `--include` options if custom targets were included, and pass `--since` with `--undo-changes` again when replaying `pr-revert` candidates.
- **Inline suppression:** Place `// tmt:ignore <reason>` on the mutated line or as a standalone comment on the line immediately above to suppress all rules on that line, or scope suppression to specific rules with `// tmt:ignore[comparison-boundary, integer-threshold] <reason>` (consecutive standalone directive lines above a statement are all checked). Inline block comments (`/* tmt:ignore[string-empty] <reason> */`) placed immediately before a subexpression are also supported and are less likely to be moved to a different line by code formatters than trailing `//` comments. To avoid hiding killable mutants on the same line, narrow a selector by replacement (`// tmt:ignore[condition-constant:true] <reason>`, including bracketed replacements such as `// tmt:ignore[empty-array:[]] <reason>`), 1-based UTF-8 byte column matching `list`/`text`/`json` `column` (`// tmt:ignore[comparison-boundary@18] <reason>`), or both (`// tmt:ignore[comparison-boundary@18:>] <reason>`). Directives apply to mutations starting on that line (or immediately below a standalone comment line); unknown rule names, malformed brackets, and directives matching no candidates emit warnings in `stats.warnings` and text/progress/list stderr output (`pr-revert`-only directives are not flagged during non-diff scans). Pass `--audit-ignores` (or `audit_ignores = true` in config) to evaluate suppressed candidates and warn when a `tmt:ignore` directive also hides `killed` or `non-viable` mutations while keeping them suppressed.

### Xcode projects, workspaces, and XCUITest E2E (macOS / iOS Simulator)

Pass a shared scheme and project-relative `.xcodeproj` or `.xcworkspace`. The Xcode backend separates `xcodebuild build-for-testing` (`--build-timeout`) from `xcodebuild test-without-building` (`--timeout`), forwards `TEST_RUNNER_TMT_SWIFT_RUN_*` environment variables, runs a per-run-token loopback HTTP trace collector so sandboxed iOS Simulator and macOS app targets can emit observations without direct host-filesystem writes, automatically bridges `XCUIApplication.launch()` calls in UI test targets inside the temporary snapshot, and inspects per-run `.xcresult` bundles via `xcresulttool` (candidates in files not compiled by the selected scheme's `.SwiftFileList` report `error`):

```sh
targeted-mutation-swift analyze . --full \
  --xcode App.xcworkspace --scheme App \
  --destination 'platform=iOS Simulator,name=iPhone 17' \
  --filter AppTests/PricingTests

# E2E / XCUITest: probe per-test reachability, narrow each mutant replay to reached tests,
# and use --progress + --checkpoint since E2E trials can take minutes each
targeted-mutation-swift analyze . \
  --xcode DemoApp.xcodeproj --scheme DemoApp \
  --destination 'platform=iOS Simulator,name=iPhone 17' \
  --per-test-reachability --deterministic --assume-standard-integer-operators \
  --progress --checkpoint /tmp/e2e-checkpoint.jsonl

# Two-stage workflow: run fast unit tests first, then send only gaps and unreached edits to E2E
targeted-mutation-swift analyze . --full --format json --out unit-gaps.json
targeted-mutation-swift analyze . --replay-survivors unit-gaps.json \
  --xcode DemoApp.xcodeproj --scheme DemoApp \
  --destination 'platform=iOS Simulator,name=iPhone 17' \
  --progress --checkpoint /tmp/e2e-survivors-checkpoint.jsonl
```

- **External state & idempotency in E2E:** E2E and UI tests run repeatedly across baseline, control, and mutated trials. Keep external state (databases, backend fixtures, Simulator state, `UserDefaults`) idempotent across failed runs—for example by using unique per-run identifiers—or pass `--after-failed-trial <CMD>` to reset shared state immediately after any failing, timed-out, or crashed trial.

### Pull requests, baselines, sharding, and CI

#### Minimal CI setup

Emit a collapsible Markdown job summary and machine-readable JSON report in a single run, using `--baseline` for gradual adoption and `--fail-on-empty` to catch misconfigured scopes:

```sh
# 1. Seed a baseline once locally (commit mutation-baseline.json)
targeted-mutation-swift analyze . --full --write-baseline mutation-baseline.json

# 2. PR CI gate: append Markdown summary + write JSON + SARIF in one pass
base="$(git merge-base HEAD origin/main)"
targeted-mutation-swift analyze . --since "$base" --undo-changes --full \
  --baseline mutation-baseline.json --fail-on-empty \
  --format markdown --markdown-summary \
  --json-out mutation-report.json --sarif-out mutation.sarif \
  >> "$GITHUB_STEP_SUMMARY"

# 3. Inspect a single finding from a JSON or JSONL report, or emit XCTest stubs
targeted-mutation-swift explain Sources/App/Pricing.swift:12:18 --from mutation-report.json
targeted-mutation-swift analyze . --full --verbose --emit-todos Tests/MutationTodoTests.swift
```

> **Note:** JSON and JSONL reports record `exitCode` as the evaluation outcome code (`0` complete, `1` baseline failure, `2` a gate failed, `3` incomplete or nothing judged). When interrupted by a signal, the CLI process itself exits with `128 + signal` (`130` for `SIGINT`, `143` for `SIGTERM`).

#### Additional PR, baseline, and sharding workflows

```sh
# PR gate: analyze changed lines + verify tracked Git hunks in discovered Swift files fail when reverted
base="$(git merge-base HEAD origin/main)"
targeted-mutation-swift analyze . --since "$base" --undo-changes \
  --full --format sarif --out mutation.sarif

# Record a structured baseline of existing gaps with file/rule/edit context and an editable `reason` field
# (existing `reason` values from `--baseline` or an existing output file are preserved on rewrite)
targeted-mutation-swift analyze . --full --write-baseline mutation-baseline.json

# Run deterministic shard 0 of 4 with baseline suppression and a crash-safe checkpoint journal
targeted-mutation-swift analyze . --full --baseline mutation-baseline.json \
  --shard 0/4 --checkpoint /tmp/mutation-shard-0.jsonl

# Resume an interrupted shard (reuses completed verdicts when workspace, options, env, and toolchain match,
# and re-evaluates only unevaluated or previously incomplete candidates;
# add --checkpoint-reset-on-mismatch to reset and start fresh if the fingerprint changed)
targeted-mutation-swift analyze . --full --baseline mutation-baseline.json \
  --shard 0/4 --checkpoint /tmp/mutation-shard-0.jsonl --resume

# Render a report directly from a saved checkpoint without building or running tests
# (pass the same scope/shard/baseline options used when creating the checkpoint)
targeted-mutation-swift analyze . --full --baseline mutation-baseline.json \
  --shard 0/4 --checkpoint /tmp/mutation-shard-0.jsonl \
  --report-only --format json --out partial-report.json
```

- **Diff & hunk reversion:** `--since <REV>` scopes candidates to added/modified lines in tracked files plus untracked matching files (when combined with `--lines`, the Git diff and `--lines` must overlap on an edited line). Adding `--undo-changes` synthesizes `pr-revert` candidates that restore each changed Git hunk in discovered present tracked Swift files to `<REV>` independently (deleted and untracked files do not emit `pr-revert` candidates).
- **Configuration files (`tmt.toml` / `tmt.json`):** Store project defaults in `tmt.toml`, `.config/tmt.toml`, `tmt.json`, or `.config/tmt.json` at the project root (if multiple candidates exist, the tool exits with an error). A `[swift]` table (`"swift": { ... }` in JSON) accepts every top-level key and overrides the top level, so one `tmt.toml` can be shared with the other TMT tools: their `[rust]`, `[c]`, `[go]`, `[kotlin]`, `[python]`, `[ts]`, and `[fstar]` tables (including nested tables) are ignored. Backend-specific defaults can be scoped under `[swift.swiftpm]` and `[swift.xcode]` tables, which override `[swift]`, so one config file works across both SwiftPM unit runs and Xcode/XCUITest runs. The top-level `[swiftpm]` and `[xcode]` tables do the same with lower precedence, but the other TMT tools reject them and keys outside a table, so keep everything under `[swift]` in a shared file. TOML does not allow an `xcode` key next to a `[swift.xcode]` table; pass the project with `--xcode` in that case. CLI flags override file defaults; pass `--config <PATH>` for an explicit file or `--no-config` to disable auto-discovery. Config-derived keys that do not apply to the active CLI mode (such as `swift_build_system` under `--xcode`, or `source_only = true` when `--audit` is passed on the CLI) are ignored with a warning rather than failing fast (explicit conflicting CLI flags still error). Unknown top-level or `[swift]` keys, unknown sections, malformed syntax, duplicate names, or control/BiDi characters (also written as escapes) anywhere in the file, including the tables of other tools, non-regular files, and files over 1 MiB are rejected.

```toml
# tmt.toml
[swift]
full = true
jobs = 4
include = ["Sources/Core/**/*.swift"]
exclude_rule = ["empty-block"]
build_cache = "../.tmt-build-cache"
fail_on_unreached = true

[swift.swiftpm]
swift_build_system = "native"

[swift.xcode]
scheme = "DemoApp"
destination = "platform=iOS Simulator,name=iPhone 17"
timeout = 300
after_failed_trial = "scripts/reset-e2e-state.sh"
```

- **Migration from other Swift mutation tools:** See [docs/migration.md](docs/migration.md) for side-by-side guidance when migrating from Muter, MutantKit, SwiftMutator, or `swift-mutation-testing`.

### Exit codes & report formats

| Exit code | Meaning |
| --- | --- |
| `0` | Analysis completed and no gate failed: no unsuppressed gaps (`unreached` edits do not count), or gaps accepted by `--no-fail-on-gaps`, `--min-score`, or `--ignore-likely-equivalent`. Also a scope without unsuppressed candidates, and `list` / `--help` / `--version` |
| `1` | Invalid CLI usage, workspace/baseline error, or unmodified baseline build/tests failed |
| `2` | Analysis completed with zero incomplete verdicts, but a gate failed: unsuppressed gaps, a score below `--min-score`, or `unreached` edits under `--fail-on-unreached` |
| `3` | Incomplete campaign (`timeout`, `unstable`, `build-error`, `error`, or `audit-disagreement`), or nothing was judged: some candidate is not suppressed, but none was killed and none is a gap (for example, every edit is `unreached` because of a wrong test filter). Takes precedence over exit `2`, whatever the gate options |
| `130` / `143` | Interrupted (`SIGINT` exits `130`, `SIGTERM` exits `143`; when interrupted during execution after candidate discovery/checkpoint setup and before report finalization, flushes a partial report with `stats.interrupted: true` and cleans up temporary workspaces) |

- **`text` (default):** For `analyze`, prints unsuppressed gaps and incomplete findings with candidate IDs, source-route reasons, suggestions, summary counts, a `Remaining gaps N` line (naming the options that accepted them when the run still exits `0`), and phase timings (sanitizing terminal escape sequences, control characters, and BiDi overrides). For `list`, prints one candidate line per entry.
- **`json` & `jsonl`:** For `analyze`, uses schema version `1` with top-level `remainingGaps` (always present, even when the gate passes), `evaluation` (`"complete"`, `"incomplete"`, or `"baseline-failed"`) and a `capabilities` object (`toolVersion`, `runner`, `sharedSchema`, `operandRecording`, `thresholdSynthesis`, `reachability`, `audit`, `auditIgnores`; `reachability` reflects the configured reachability/pruning mode: `"per-test"` for `--per-test-reachability`, `"site"` by default or under `--deterministic`, and `"none"` under `--conventional` or `--source-only`; optional when decoding older schema 1 reports). Totals are recomputed from the findings when a report is read back, so older reports follow the current rules. `jsonl` emits a summary header object on line 1 followed by one `Finding` record per line; deduplicated candidates retain their own ID and reference the evaluated owner via `reusedFrom` (`stats.sourceRoutes` counts unique source-worker evaluations excluding reused aliases). When the baseline build or test suite fails, structured output formats (`--format json|jsonl|sarif|markdown|html` or `--out` / `--<format>-out`) still write a valid `"baseline-failed"` report before exiting `1`. For `list`, `json` emits a `Candidate` array and `jsonl` emits one `Candidate` per line without a header.
- **`sarif` (`analyze` only):** SARIF 2.1.0 with `tool.driver.version`, `utf16CodeUnits` columns (omitting invalid/missing columns), percent-encoded `%SRCROOT%`-relative URIs (upload with the project directory as the SARIF source root), `targetedMutationId/v1` partial fingerprints, structured `result.properties` (`findingId`, `status`, `evidence`, `rule`, `before`, `after`, `expression`, `reachedTests`, etc.), level `warning` for gaps, `note` for `unreached` edits, and `error` for incomplete verdicts, `invocations[0].exitCode` / `exitCodeDescription` for the gate result, `run.properties.remainingGaps`, and `toolExecutionNotifications` for baseline failures and warnings (`list --format sarif` exits `1`).
- **`markdown` & `html` (`analyze` only):** Both show the gate result with its exit code and reason. `--format markdown` emits a GitHub Step Summary / PR-comment summary table and findings list with copy-pasteable finding IDs (pass `--markdown-summary` or `markdown_summary = true` to collapse per-file and findings tables in `<details>` blocks); `--format html` emits a self-contained single-file HTML report with interactive status filtering, likely-equivalent guidance, and HTML-escaped content.
- **Migration score gate (`--min-score` & `--ignore-likely-equivalent`):** By default, any unsuppressed gap (including likely-equivalent gaps) exits `2`. Passing `--min-score <0..100>` (or `min_score` in config) computes `killed / (killed + unsuppressed gaps) * 100` (excluding `unreached`, `non-viable`, `suppressed`, and `incomplete`) and exits `0` when the score meets the threshold (`incomplete` still exits `3`); reports still state the number of remaining gaps. The threshold replaces only the default per-gap gate: an explicit `--fail-on-gaps` (or `fail_on_gaps = true`) still applies, `--no-fail-on-gaps` does not disable the threshold, and `--fail-on-unreached` is checked in addition to both. Passing `--ignore-likely-equivalent` (or `ignore_likely_equivalent = true` in config) excludes likely-equivalent gaps from exit-code gating only while keeping the reported mutation score and distinct `(N likely-equivalent)` tally intact (never excludes `unreached` edits or `incomplete` verdicts).

---

## CLI Reference

Usage: `targeted-mutation-swift [analyze|list] [PROJECT] [OPTIONS]`

### Scope & Selection

| Option | Description |
| --- | --- |
| `[PROJECT]` | Package or project directory to analyze (default: current directory `.`) |
| `--list` | Alias for the `list` subcommand; preview candidates without building or testing |
| `--include <PATH\|GLOB>` | Keep only project-relative paths matching `<PATH\|GLOB>` (existing files/dirs match literally; repeatable; enables test-target discovery in SwiftPM) |
| `--exclude <PATH\|GLOB>` | Exclude project-relative paths matching `<PATH\|GLOB>` (existing files/dirs match literally; repeatable) |
| `--lines <FILE[:LINE[-LINE]]>` | Restrict candidates to overlapping project-relative file/line spans (repeatable) |
| `--since <REV>` | Restrict to lines changed since Git `<REV>` plus untracked files (use `git merge-base` on diverged branches) |
| `--undo-changes` | Also evaluate inverse tracked Git hunks (`pr-revert`); requires `--since` |
| `--rule <RULE>` | Keep only candidates from `<RULE>` (repeatable) |
| `--exclude-rule <RULE>` | Exclude candidates from `<RULE>` (repeatable; also accepts `string-empty:messages` for syntax-based exclusion of string literals passed to `print`/`debugPrint`/`dump`/`NSLog`/`os_log`/`fatalError`/`preconditionFailure`/`assertionFailure`, assertion messages in `assert`/`precondition`, and `*Log`/`*Logger` method calls including structured `metadata: ["key": ...]` and `[metadataKey: "..."]` keys while preserving candidate IDs and business/API strings) |
| `--candidate <ID>` | Evaluate only specific candidate IDs from `list` or a prior report (repeatable) |
| `--replay-survivors <PATH>` | Re-evaluate gaps and `unreached` edits from a prior schema 1 JSON or JSONL report |
| `--allow-stale-survivors` | With `--replay-survivors`, skip stale IDs and evaluate remaining valid candidates instead of exiting `1` |
| `--fail-on-empty` | Exit `1` when no mutation candidates are selected (also `fail_on_empty` in config) |
| `--shard <INDEX/TOTAL>` | Select deterministic zero-based hash shard `INDEX` of `TOTAL` |
| `--workspace-root <PATH>` | Enclosing directory to snapshot when the package uses local relative dependencies |
| `--config <PATH>` / `--no-config` | Load defaults from an explicit `.toml`/`.json` file, or disable automatic `tmt.toml`/`tmt.json` discovery |

### Catalogue & Soundness

| Option | Description |
| --- | --- |
| `--list-rules` | Print every rule with its profile (`default`, `default+` for rules that `--full` extends, `full`), group, and an example, then exit |
| `--full` | Enable the full Swift and Apple syntax mutation catalogue instead of the default `targeted` profile |
| `--source-only` | Evaluate the full catalogue purely via isolated per-mutant source builds |
| `--deterministic` / `--conventional` | By default, a complete control trace settles unreached sites and certified input gaps in the targeted profile. With an empty or partial trace, TMT evaluates edits directly from source and leaves surviving edits as `source-survivor`. [Static detection has limits](docs/design/execution.md#trace-coverage-and-source-confirmation). A passing source edit at an unobserved site does not establish that the tests reached it. Use `--deterministic` only when execution is repeatable and all processes inherit `TMT_SWIFT_RUN_*`. It also extends input-gap pruning to eligible full-profile edits. `--conventional` disables pruning and retains source confirmation for partial traces |
| `--per-test-reachability` | Probe per-test reachability after the shared control run, record `reachedTests` on findings, and narrow shared replays to the tests that reached each site (assumes individual tests can run independently; in `--conventional` mode, surviving narrowed replays re-verify against the full suite) |
| `--assume-standard-integer-operators` | Certify fixed-width `Swift.Int` comparisons (`<`, `<=`, `>`, `>=`, `==`, `!=`), integer-literal intervals, and scalar `Int` return values from runtime observations (and reuse semantically equivalent static `Int` comparison verdicts under `--deterministic`) |
| `--audit` | Re-run shared-bundle verdicts as isolated source builds and check distinguishing and failing-test agreement (`audit-disagreement` on mismatch; incompatible with `--source-only`) |
| `--audit-ignores` | Evaluate `tmt:ignore`-suppressed candidates too and emit a warning when a directive hides `killed` or `non-viable` mutations (findings remain `suppressed`; also `audit_ignores` in config) |

### Execution, Toolchains & Caching

| Option | Description |
| --- | --- |
| `--filter <PATTERN>` (or `--test`) | Test filter (repeatable; also `filter` as string or array in config): SwiftPM `--filter` regex or Xcode `-only-testing:` identifier (e.g. `Target/Suite/testMethod()` or `Target/Suite/testMethod(_:)` for Swift Testing, `Target/TestCase/testMethod` for XCTest) |
| `--skip-filter <PATTERN>` | Exclude matching tests (repeatable; also `skip_filter` as string or array in config): SwiftPM `--skip` regex or Xcode `-skip-testing:` identifier. When combined with `--filter` on Xcode, tests are enumerated via `-enumerate-tests` so skipped tests are excluded before invoking `xcodebuild` (fail-closed if enumeration fails) |
| `--xcode <PATH>` | Analyze a project-relative `.xcodeproj` or `.xcworkspace` on macOS (requires `--scheme`) |
| `--scheme <NAME>` | Shared Xcode scheme to build and test (requires `--xcode`) |
| `--destination <DEST>` | Xcode destination specifier (default: `platform=macOS`; requires `--xcode`) |
| `--swift <PATH>` | SwiftPM driver executable (overrides `TMT_SWIFT_DRIVER` and platform default) |
| `--swift-build-system <SYSTEM>` | Pass `--build-system native` or `--build-system swiftbuild` to SwiftPM |
| `-j, --jobs <N>` | Total build concurrency budget `1...64` (default: `min(4, cores)`) |
| `-w, --workers <N>` | Parallel candidate evaluation workers `1...16` (also `workers` in config; clones Xcode Simulator destinations automatically via `simctl clone` and cleans up on exit/interrupt; physical devices reject `--workers > 1`) |
| `--skip-siblings <off\|expression\|statement>` | Opt-in partial evaluation mode (also `skip_siblings` in config): after a real survivor (`source-survivor`, `assertion-gap`, or `input-gap`, excluding `unreached`, baseline-suppressed, and ignored edits), skip remaining unevaluated siblings sharing the same expression (`expression`) or statement (`statement`) and rule (`evidence: "sibling-survivor"`, counted in `stats.siblingSkipped`; incompatible with `--min-score` and `--audit`) |
| `--timeout <SECONDS>` | Per-test-run timeout in `(0, 86400]`s (default: adaptive `clamp(5s + 5×baseline, 10s...120s)`, `120s` for baseline; baseline timeouts report this flag) |
| `--timeout-as-killed` | Count mutant test timeouts (activated shared-replay or source-replay) as `killed` (`failedTests: ["timeout"]`) instead of `incomplete`; build and baseline timeouts remain unaffected |
| `--build-timeout <SECONDS>` | Per-build timeout in `(0, 86400]`s (default: `600`; baseline build timeouts report this flag) |
| `--kill-grace <SECONDS>` | SIGTERM grace period in `[0, 300]`s before escalating to `SIGKILL` on timeout or interrupt (default: `0`; also `kill_grace` in config; `stats.killGraceExited` and `stats.killGraceEscalations` are always emitted in JSON/JSONL, even when `0`). Note: Swift test processes exit immediately on `SIGTERM` unless your test helper installs a signal handler for cleanup |
| `--after-abnormal-exit <CMD>` | Shell command run via `/bin/sh -c` after a test process times out, crashes, or terminates by signal (also `after_abnormal_exit` in config; runs in the isolated lane's project directory inheriting parent environment plus `TMT_ABNORMAL_EXIT_REASON`; not run on normal test passes or assertion failures; may run concurrently across parallel source workers so keep cleanup idempotent; counted in `stats.afterAbnormalExitRuns` with failures recorded as warnings; note that container session labels derived from the parent `targeted-mutation-swift` process stay alive mid-run, so label resources with the test PID/start time if reaping mid-campaign; treat auto-discovered `tmt.toml`/`tmt.json` as part of the trusted repository boundary, or pass `--no-config`) |
| `--after-failed-trial <CMD>` | Shell command run via `/bin/sh -c` after any non-passing test trial (`failed`, `timeout`, `crash`, `signal-<N>`, `unconfirmed`; also `after_failed_trial` in config; runs in the isolated lane's project directory inheriting parent environment plus `TMT_TRIAL_OUTCOME`, counted in `stats.afterFailedTrialRuns`, with hook failures recorded as warnings; treat auto-discovered `tmt.toml`/`tmt.json` as part of the trusted repository boundary, or pass `--no-config`) |
| `--build-cache <PATH>` | Trusted directory disjoint from `--workspace-root` for reusing validated SwiftPM or Xcode baseline build artifacts |
| `--build-log <PATH>` | Save full build command outputs (with phase headers) to `<PATH>` |

### Baselines, Checkpoints & Output

| Option | Description |
| --- | --- |
| `--baseline <PATH>` | Suppress gaps and `unreached` edits matching `<PATH>` (structured schema 1 baseline with optional `reason`, metadata-bearing entry array, legacy JSON ID array, or prior JSON report). When an entry carries structured metadata (`file`, `rule`, `before`, `after`, normalized `comparison`), all present fields are verified against the finding; mismatches are not suppressed and emit a warning in `stats.warnings` and SARIF `toolExecutionNotifications` |
| `--write-baseline <PATH>` | Atomically write current gaps, `unreached` edits, and baseline-suppressed candidates as a structured schema 1 baseline (`id`, `file`, `line`, `rule`, `before`, `after`, `reason`, optional normalized `comparison`), preserving existing non-empty `reason` entries for matching metadata. When scoped (`--lines`, `--rule`, `--include`, `--since`, etc.), out-of-scope entries in an existing file are preserved by default; unscoped 0-candidate runs refuse to clear a non-empty baseline unless `--replace-baseline` is passed |
| `--replace-baseline` | With `--write-baseline`, replace an existing baseline file entirely instead of merging out-of-scope entries |
| `--checkpoint <PATH>` | Persist completed non-incomplete verdicts to a locked journal file (use one file per shard); interrupted runs still emit partial reports with `stats.interrupted` and `stats.unevaluated` |
| `--resume` | Reuse completed verdicts from `--checkpoint <PATH>` when snapshot, candidates, options, env, and toolchain match, re-evaluating only unevaluated or previously incomplete candidates |
| `--checkpoint-reset-on-mismatch` | With `--resume`, truncate and restart a valid non-hard-linked `--checkpoint` cleanly instead of exiting `1` when the campaign fingerprint no longer matches (also `checkpoint_reset_on_mismatch` in config; ignored when `--resume` is not passed via config) |
| `--report-only` | With `--checkpoint <PATH>`, render a report from saved verdicts plus unevaluated entries without building or running tests |
| `--format <text\|json\|jsonl\|sarif\|markdown\|html>` | Primary output format (default: `text`) |
| `--fail-on-gaps` / `--no-fail-on-gaps` | Exit `2` when unsuppressed gaps remain, or report them and exit `0` (also `fail_on_gaps` in config). On by default without `--min-score`; an explicit choice also applies together with `--min-score`. `incomplete` still exits `3` |
| `--fail-on-unreached` | Also exit `2` when `unreached` edits remain (default off; also `fail_on_unreached` in config) |
| `--min-score <PERCENT>` | Require `killed / (killed + unsuppressed gaps) * 100 >= PERCENT` (`0...100`) to exit `0` |
| `--ignore-likely-equivalent` | Exclude likely-equivalent gaps from exit-code gating only (keeps reported mutation score and distinct tally; never excludes `unreached` or `incomplete`) |
| `--markdown-summary` | Collapse Markdown per-file and findings tables in `<details>` blocks for compact PR summaries |
| `--out <PATH>` | Write the primary formatted report atomically to `<PATH>` instead of stdout |
| `--<format>-out <PATH>` | Also write `text`, `json`, `jsonl`, `sarif`, `markdown`, or `html` to `<PATH>` from the same run (e.g. `--json-out report.json --html-out report.html`) |
| `--progress` | Opt-in stderr progress output (off by default; also `progress = true` in `tmt.toml`): prints phase transitions, baseline-based initial ETA at evaluation start, periodic long-build activity/elapsed/timeout heartbeats, and throttled candidate completion progress with live ETA and cumulative timeout count/duration |
| `-h, --help` / `--version` | Show CLI usage or print version |

---

## Architecture, Formal Models & Operational Notes

### Hybrid replay pipeline

See [docs/design/execution.md](docs/design/execution.md) for the execution architecture:

1. **Snapshot & baseline validation:** Copies the workspace (using APFS `clonefile` on macOS when available) into a private directory, builds the unmodified package, runs the selected tests (capturing structured Swift Testing event streams via `--event-stream-output-path` so duplicate test names across suites remain unique), and locks in the exact passing test inventory across XCTest and Swift Testing.
2. **Shared test bundle & direct `.xctest` replay (SwiftPM & Xcode):** Instruments every edit of the default profile that Swift can switch at run time, also when the edits are nested, and in `--full` mode also eligible `if`/`guard`/`while` conditions (`condition-constant`, `condition-negation`), logical `&&`/`||` expressions with short-circuit truth-table observation, explicit-return ternaries (`ternary-branch`, `ternary-swap`), non-optional explicit-return `??` fallbacks (`null-fallback`), explicit `Int` arithmetic/bitwise single-return functions, and safe single-line literal expressions (`float-literal`, `integer-literal`, `boolean-literal`, non-localized/non-message `string-empty`) including inside safe attributes (`@MainActor`, `@Observable`, etc.), local variable initializers, and non-builder computed properties—into one shared build. Operands are evaluated once, in their original order. The right side of `&&`, `||`, and `??` stays lazy. Where any source file of the project declares an overload, the written expressions are switched directly. Overloads from other modules are not visible to the scanner, so check those with `--audit`. An edit of `??` whose type would differ in the source (`x ?? 0` with a `Double?` is a `Double`, `(0)` alone is an `Int`) gets its own source build. If the compiler rejects the instrumented code, the error positions decide the next step: a site whose operands do not fit the generic helper is written out as plain source alternatives, an alternative that does not compile is type checked once more on its own and reported as `non-viable` only if the compiler rejects it there too, and only then does a site or a file leave the shared bundle. With a complete trace, the default mode reports sites without a hit as `unreached`. If the control run reached none of the edits, or a UI test file did not compile with the trace settings for its app, a missing event proves nothing: the run prints a warning and evaluates every edit. After verifying that the unactivated control matches the baseline inventory and recording reachability, per-process nearest observed integer values (merged across child processes), operand buckets, non-`Int` guards, and boolean/branch/short-circuit outcomes, each variant is toggled via environment variables (`TMT_SWIFT_RUN_*`) and checked for direct original-vs-mutant divergence (`assertion-gap`) on pure local/parameter expressions. When `--filter` and `--skip-filter` are unset and direct `.xctest` bundle invocation reproduces the baseline inventory, SwiftPM replays invoke `xctest` (macOS) or the test bundle executable (Linux) directly to skip `swift test` driver overhead.
3. **Byte-identical & semantic equivalence deduplication:** Candidates producing the exact same UTF-8 byte edit and observation buckets share one evaluation (`reusedFrom` in JSON), preferring richer shared-schema owners while preserving distinct rule identities and per-ID baseline suppressions. Under `--deterministic --assume-standard-integer-operators` (without `--audit`), semantically equivalent static `Int` comparisons at the same site (such as `x >= 18` → `x > 18` and `x >= 19`, or `x < 18` and `!(x >= 18)`) also reuse one replay verdict.
4. **Isolated source fallback & schema-ineligibility diagnostics:** Candidates without a shared schema (such as statement/block deletions, Apple-specific edits, `#if` conditional code, `@inlinable` declarations, enum raw values, patterns, or default arguments, and with rules of the full profile also closures, result builders, and stored properties), rejected shared builds, or unactivated shared runs fall back automatically to worker-isolated source builds (`sourceRoutes` records the route reason, and `schemaIneligibleReason` / `stats.schemaIneligibleReasons` break down why each `no-shared-schema` candidate was excluded). With `--workers N`, both SwiftPM and Xcode (macOS and auto-cloned Simulator destinations) run isolated worker lanes in parallel.
5. **Opt-in baseline build cache (`--build-cache`):** Maintains a `flock`-guarded (`0700`) pristine baseline build image per `(workspace, project)` (and per `(container, scheme, destination)` for Xcode) in a directory disjoint from `--workspace-root`. Cache keys fingerprint sources, permissions, dependencies, environment, and toolchain/SDK versions (`xcodebuild -version` and `-showsdks` for Xcode) while remaining reusable across `--filter` and `--skip-filter` changes. Each run still executes the baseline build and test suite to validate reuse; busy cache slots fall back to a fresh private lane, and non-timeout cached build failures or unconfirmed cached test launches retry from clean artifacts (real test failures or timeouts discard the cached image and fail the baseline).

### Determinism & machine-checked invariants

- **`--deterministic` and `--assume-standard-integer-operators`:** `--deterministic` declares that test execution and reachability are repeatable, that any subprocesses spawned under test inherit `TMT_SWIFT_RUN_*` and share the trace directory, and that pure boolean/logical/ternary/`??` expressions resolve to standard Swift operators without custom side-effecting overloads. Pairing it with `--assume-standard-integer-operators` prunes proven `input-gap` survivors directly from baseline observations without re-running tests (across comparison boundaries, `±1` thresholds/margins, `comparison-operator`, comparison-RHS `integer-literal` intervals, pure `condition-constant`/`return-value`, pure short-circuit `logical-operator`/`logical-operand`, pure `ternary-branch`, pure `null-fallback`, and scalar `Int` `return-value`), assuming `<`/`<=`/`>`/`>=`/`==`/`!=` and `Int` arithmetic resolve to Swift's standard fixed-width `Swift.Int` behavior. Runtime observations verify exact `Swift.Int.self` types and disqualify generic/mixed non-`Int` call sites automatically.
- **Formal models (`formal/`):**
  - [formal/Boundary.lean](formal/Boundary.lean): Lean 4 proofs of the exact distinguishing integer buckets (`equal`, `left`, `right`) for `<`, `<=`, `>`, `>=` boundary swaps and `±1` threshold shifts.
  - [formal/Coalescing.lean](formal/Coalescing.lean): Lean 4 proof of right-associated `??` chain link removal semantics for pure `Option` values.
  - [formal/Campaign.tla](formal/Campaign.tla), [formal/Progress.tla](formal/Progress.tla), [formal/Performance.tla](formal/Performance.tla), [formal/ProcessCleanup.tla](formal/ProcessCleanup.tla), [formal/E2EReachability.tla](formal/E2EReachability.tla), [formal/SimulatorPool.tla](formal/SimulatorPool.tla), and [formal/SharedBuildRepair.tla](formal/SharedBuildRepair.tla): TLA+ specifications model-checked with TLC covering exclusive worker ownership, checkout restoration before durable checkpointing, monotone progress reporting, pristine build-cache publication, PID-reuse-safe detached process cleanup, per-test reachability narrowing soundness, leak-free cloned Simulator lifecycle cleanup, and the repair of a shared build that does not compile.

### Operational caveats

- **Checkout restoration & external state:** Each test invocation backs up the lane's checkout immediately beforehand and restores it afterward (in source builds, the mutated source file is then restored to its original snapshot), and macOS timeouts/interrupts also stop detached child processes tracked via `libproc`. Keep state outside the checkout (databases, network services, fixed ports, Simulator state) repeatable across runs, and ensure build plugins and tests tolerate directory relocation.
- **Shared control inventory mismatches:** When the shared control run passes with a different test inventory than the baseline, `targeted-mutation-swift` warns with `missing` / `extra` test names and falls back to isolated source builds. A common cause is run-specific values (UUIDs, random hex tokens, timestamps, or generated IDs) inside Swift Testing parameterized display names or dynamically named tests—the warning includes a masked example (such as `(e.g. .../<UUID>)`) so you can locate and stabilize those display names.
- **Interruptions (`SIGTERM`) through wrappers and shims:** When invoking `targeted-mutation-swift` through a wrapper or shim (such as `swift package --disable-sandbox tmt`, `mint run`, `swiftly`, `asdf`, or `mise`) under `timeout -s TERM` or a CI job timeout, the wrapper may exit before the underlying `targeted-mutation-swift` process finishes flushing its partial report and cleaning up temporary workspaces—making the output file appear empty or incomplete immediately after `timeout` returns. Invoke the `targeted-mutation-swift` binary directly (or wait for the underlying process to close the output file) when scripting `SIGTERM`-bounded runs.
- **Timing metrics:** `stats.timing` sums task durations within each phase; parallel worker phases can exceed wall-clock `elapsedSeconds`. Always compare end-to-end `elapsedSeconds` across runs.
- **Xcode qualification:** Xcode projects separate `build-for-testing` (`baseline-build` / `shared-build` / `source-build`) from `test-without-building` (`baseline-xcode` / `shared-replay` / `source-xcode`), enabling shared-bundle replay via `TEST_RUNNER_TMT_SWIFT_RUN_*`, per-run loopback HTTP trace collection, automatic `XCUIApplication.launch()` environment forwarding, and automatic fallback to isolated source builds for unsupported sites. Bundled fixtures cover both a macOS host XCTest scheme (`--xcode-only`) and an iOS Simulator XCUITest app scheme (`--xcode-ui`); qualify physical-device schemes on representative application targets.

---

## Development & Benchmarks

```sh
# Run unit tests
swift test --jobs 4

# End-to-end SwiftPM smoke verification (XCTest + Swift Testing, source audit, checkpoints, and sharding)
python3 benchmarks/smoke.py "$(swift build --show-bin-path)/targeted-mutation-swift"

# Compare the default profile and --full on a small SwiftPM order calculation
python3 benchmarks/profiles.py --quick --full --before /path/to/previous/targeted-mutation-swift --after "$(swift build --show-bin-path)/targeted-mutation-swift"

# End-to-end Xcode smoke verification (macOS with Xcode and xcodegen installed)
python3 benchmarks/smoke.py "$(swift build --show-bin-path)/targeted-mutation-swift" --xcode-only

# End-to-end iOS Simulator XCUITest smoke verification (macOS with Xcode, xcodegen, and an available iOS Simulator)
python3 benchmarks/smoke.py "$(swift build --show-bin-path)/targeted-mutation-swift" --xcode-ui

# Formal verification (Lean 4 & TLA+ TLC)
lean formal/Boundary.lean
lean formal/Coalescing.lean
tla2tools -config formal/Campaign.cfg formal/Campaign.tla
tla2tools -config formal/Progress.cfg formal/Progress.tla
tla2tools -config formal/Performance.cfg formal/Performance.tla
tla2tools -config formal/ProcessCleanup.cfg formal/ProcessCleanup.tla
tla2tools -config formal/E2EReachability.cfg formal/E2EReachability.tla
# Check shared-build repair and its expected counterexamples
sh scripts/verify-shared-build.sh
```

- **Host SwiftSyntax fast build:** Setting `TMT_SWIFT_HOST_LIB` to a toolchain library directory providing compatible `SwiftSyntax` / `SwiftParser` / `SwiftOperators` modules builds without fetching `swift-syntax` from GitHub (see [Package.swift](Package.swift)).
- **Benchmarks:** [benchmarks/compare.py](benchmarks/compare.py) benchmarks matched comparison edits and verdicts against MutantKit 1.3.2 (`--require-schemata`), [benchmarks/profiles.py](benchmarks/profiles.py) compares the cost and the findings of the default profile and `--full`, and [benchmarks/performance.py](benchmarks/performance.py) compares build counts, shared replay, edit deduplication, and `--build-cache` hit/miss timings across revisions (recorded results in [benchmarks/results/](benchmarks/results/)).

---

## Other Language Implementations

Targeted Mutation Testing shares a common vocabulary and workflow across languages:

- **Rust (`cargo tmt`):** [https://github.com/t-k/targeted-mutation](https://github.com/t-k/targeted-mutation)
- **TypeScript / JavaScript (`targeted-mutation`):** [https://github.com/t-k/targeted-mutation-ts](https://github.com/t-k/targeted-mutation-ts)
- **Go:** [https://github.com/t-k/targeted-mutation-go](https://github.com/t-k/targeted-mutation-go)
- **Kotlin:** [https://github.com/t-k/targeted-mutation-kotlin](https://github.com/t-k/targeted-mutation-kotlin)
- **F\* and Pulse:** [https://github.com/t-k/targeted-mutation-fstar](https://github.com/t-k/targeted-mutation-fstar)
- **Python:** [https://github.com/t-k/targeted-mutation-python](https://github.com/t-k/targeted-mutation-python)

---

## License

Apache License 2.0. See [LICENSE](LICENSE).
