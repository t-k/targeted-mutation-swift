import Foundation
import Testing
@testable import TMTCore

@Test func ruleValidationRejectsUnknownRulesWithSuggestion() throws {
    // Valid rules pass.
    try Scanner.validateRules(["comparison-boundary", "integer-threshold", "pr-revert"], allowExcludeOnly: false)
    try Scanner.validateRules(["string-empty:messages", "empty-block"], allowExcludeOnly: true)

    // Exclude-only selector is rejected in --rule.
    do {
        try Scanner.validateRules(["string-empty:messages"], allowExcludeOnly: false)
        Issue.record("Expected error for exclude-only rule in --rule")
    } catch let error as TMTError {
        #expect(error.description.contains("only supported with --exclude-rule"))
    }

    // Typo suggests closest known rule.
    do {
        try Scanner.validateRules(["comparison-boundry"], allowExcludeOnly: false)
        Issue.record("Expected error for typo in --rule")
    } catch let error as TMTError {
        #expect(error.description.contains("Unknown rule 'comparison-boundry'"))
        #expect(error.description.contains("Did you mean 'comparison-boundary'?"))
    }

    // Typo in --exclude-rule also suggests closest known rule.
    do {
        try Scanner.validateRules(["integer-threshhold"], allowExcludeOnly: true)
        Issue.record("Expected error for typo in --exclude-rule")
    } catch let error as TMTError {
        #expect(error.description.contains("Unknown rule 'integer-threshhold'"))
        #expect(error.description.contains("Did you mean 'integer-threshold'?"))
    }

    // Completely unrelated rule fails without misleading suggestion.
    do {
        try Scanner.validateRules(["zzzzzzzzzz"], allowExcludeOnly: false)
        Issue.record("Expected error for unknown rule")
    } catch let error as TMTError {
        #expect(error.description.contains("Unknown rule 'zzzzzzzzzz'"))
        #expect(!error.description.contains("Did you mean"))
    }

    // Config file also validates rule and exclude_rule.
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-rulecfg-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let badCfg = dir.appendingPathComponent("tmt.toml")
    try "exclude_rule = [\"comparison-boundry\"]\n".write(to: badCfg, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badCfg) }

    let failEmptyCfg = dir.appendingPathComponent("ok.toml")
    try "fail_on_empty = true\n".write(to: failEmptyCfg, atomically: true, encoding: .utf8)
    #expect(try ProjectConfig.load(from: failEmptyCfg).failOnEmpty == true)
}

@Test func allScannedRulesAreRegisteredInKnownRules() throws {
    let sample = """
    func demo(_ x: Int, _ y: Int, _ flag: Bool, _ text: String?) -> Int {
        var total = x + y
        total += 1
        let ok = (x >= 10 && y < 20) || !flag
        if ok {
            let list = [1, 2, 3]
            let dict = ["a": 1]
            let s = text ?? "fallback"
            _ = list.first
            _ = dict.isEmpty
            _ = s.hasPrefix("a")
            for i in 0..<3 {
                if i == 1 { continue }
                break
            }
            return flag ? 1 : 2
        } else {
            return -total
        }
    }
    """
    let candidates = try Scanner.scan(file: "Demo.swift", source: sample, full: true)
    #expect(!candidates.isEmpty)
    for c in candidates {
        #expect(Scanner.knownRules.contains(c.rule), "Unregistered rule: \(c.rule)")
    }
}

@Test func selectionValidationAndFailOnEmptySatisfyPICTMatrix() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-pict-sel-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir.appendingPathComponent("Sources/CheckoutRules"), withIntermediateDirectories: true)
    try """
    public func freeShipping(_ subtotal: Int) -> Bool {
        subtotal >= 5_000
    }
    """.write(to: dir.appendingPathComponent("Sources/CheckoutRules/Eligibility.swift"), atomically: true, encoding: .utf8)

    struct Row {
        let command: String
        let ruleSpec: String
        let lineSpec: String
        let scopeMatch: String
        let failOnEmpty: Bool
    }
    // All 11 rows from docs.local/coverage-ledger/dogfood-selection.tsv
    let rows: [Row] = [
        Row(command: "analyze", ruleSpec: "valid", lineSpec: "valid", scopeMatch: "non_empty", failOnEmpty: false),
        Row(command: "analyze", ruleSpec: "unknown_rule", lineSpec: "none", scopeMatch: "non_empty", failOnEmpty: false),
        Row(command: "analyze", ruleSpec: "valid", lineSpec: "out_of_range", scopeMatch: "non_empty", failOnEmpty: false),
        Row(command: "analyze", ruleSpec: "valid", lineSpec: "none", scopeMatch: "empty_include", failOnEmpty: true),
        Row(command: "list", ruleSpec: "valid", lineSpec: "none", scopeMatch: "empty_include", failOnEmpty: true),
        Row(command: "list", ruleSpec: "messages_in_rule", lineSpec: "none", scopeMatch: "non_empty", failOnEmpty: false),
        Row(command: "analyze", ruleSpec: "messages_in_rule", lineSpec: "none", scopeMatch: "non_empty", failOnEmpty: true),
        Row(command: "list", ruleSpec: "valid", lineSpec: "valid", scopeMatch: "empty_include", failOnEmpty: true),
        Row(command: "list", ruleSpec: "unknown_rule", lineSpec: "none", scopeMatch: "non_empty", failOnEmpty: true),
        Row(command: "list", ruleSpec: "valid", lineSpec: "out_of_range", scopeMatch: "non_empty", failOnEmpty: true),
        Row(command: "list", ruleSpec: "valid", lineSpec: "none", scopeMatch: "empty_include", failOnEmpty: false),
    ]

    for row in rows {
        var config = Configuration(project: dir, swift: "/unused")
        config.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
        config.failOnEmpty = row.failOnEmpty
        switch row.ruleSpec {
        case "valid": config.rules = ["comparison-boundary"]
        case "unknown_rule": config.rules = ["comparison-boundry"]
        case "messages_in_rule": config.rules = ["string-empty:messages"]
        default: break
        }
        switch row.lineSpec {
        case "valid": config.lines = [try SourceLines("Sources/CheckoutRules/Eligibility.swift:2")]
        case "out_of_range": config.lines = [try SourceLines("Sources/CheckoutRules/Eligibility.swift:1000")]
        default: break
        }
        if row.scopeMatch == "empty_include" {
            config.includes = ["Source/**/*.swift"]
        }

        let shouldFail = row.ruleSpec != "valid" || row.lineSpec == "out_of_range" || row.scopeMatch == "empty_include"
        if shouldFail {
            #expect(throws: TMTError.self) {
                if row.command == "list" {
                    _ = try Campaign.preview(config)
                } else {
                    _ = try Campaign.run(config)
                }
            }
        } else {
            let listed = try Campaign.preview(config)
            #expect(listed.count == 1)
        }
    }

    // Verify empty-scope reason surfaces in text report when failOnEmpty is off (legitimate --exclude).
    var emptyReportConfig = Configuration(project: dir, swift: "/unused")
    emptyReportConfig.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
    emptyReportConfig.excludes = ["Sources/**/*.swift"]
    let emptyReport = try Campaign.run(emptyReportConfig)
    #expect(emptyReport.candidates == 0)
    #expect(emptyReport.stats.emptyScopeReason == "no source files matched --include/--exclude")
    let text = String(decoding: try Reporting.report(emptyReport, as: .text), as: UTF8.self)
    #expect(text.contains("No candidates selected: no source files matched --include/--exclude"))
}

@Test func ternaryAndCompoundComparisonsEmitIntegerThresholds() throws {
    let source = """
    func shippingCost(express: Bool, subtotal: Int) -> Int {
        express ? 15 : (subtotal >= 5_000 ? 0 : 5)
    }
    func directTernary(_ subtotal: Int) -> Int {
        subtotal >= 5_000 ? 0 : 5
    }
    func compound(_ a: Int, _ b: Int) -> Bool {
        a >= 10 && b < 20
    }
    """
    let defaultCandidates = try Scanner.scan(file: "Delivery.swift", source: source, full: false)
    let line2Thresholds = defaultCandidates.filter { $0.line == 2 && $0.rule == "integer-threshold" }
    #expect(Set(line2Thresholds.map(\.after)) == Set(["4999", "5001"]))

    let line5Thresholds = defaultCandidates.filter { $0.line == 5 && $0.rule == "integer-threshold" }
    #expect(Set(line5Thresholds.map(\.after)) == Set(["4999", "5001"]))

    let line8Thresholds = defaultCandidates.filter { $0.line == 8 && $0.rule == "integer-threshold" }
    #expect(Set(line8Thresholds.map(\.after)) == Set(["9", "11", "19", "21"]))

    let fullCandidates = try Scanner.scan(file: "Delivery.swift", source: source, full: true)
    let fullLine2Thresholds = fullCandidates.filter { $0.line == 2 && $0.rule == "integer-threshold" }
    #expect(Set(fullLine2Thresholds.map(\.after)) == Set(["4999", "5001"]))
}

@Test func baselineMergePreservesOutOfScopeAndSatisfiesPICTMatrix() throws {
    let candidates = try Scanner.scan(
        file: "Sources/A.swift",
        source: "func a(_ x: Int) -> Bool { x >= 10 }\nfunc b(_ y: Int) -> Bool { y >= 20 }\n",
        full: false
    )
    try #require(candidates.count >= 4)
    let c0 = candidates[0]
    let c1 = candidates[1]
    let existing = [
        BaselineEntry(id: c0.id, file: c0.file, line: c0.line, rule: c0.rule, before: c0.before, after: c0.after, reason: "keep-in-scope"),
        BaselineEntry(id: c1.id, file: c1.file, line: c1.line, rule: c1.rule, before: c1.before, after: c1.after, reason: "keep-out-of-scope")
    ]

    // 1. Scoped run evaluating only c0 as a gap preserves c1 and its reason.
    let scopedGapReport = Report(findings: [Finding(c0, .inputGap, "observed")], stats: RunStats(), elapsedSeconds: 0.1)
    let merged = try Reporting.mergedBaseline(scopedGapReport, existingEntries: existing, isScoped: true, replace: false)
    #expect(merged.total == 2)
    #expect(merged.preservedOutOfScope == 1)
    #expect(merged.added == 0)
    #expect(merged.removed == 0)
    let decodedMerged = try JSONDecoder().decode(BaselineDocument.self, from: merged.data)
    #expect(decodedMerged.entries.first(where: { $0.id == c1.id })?.reason == "keep-out-of-scope")
    #expect(decodedMerged.entries.first(where: { $0.id == c0.id })?.reason == "keep-in-scope")

    // 2. Scoped run with 0 candidates preserves all existing entries.
    let emptyReport = Report(findings: [], stats: RunStats(), elapsedSeconds: 0.1)
    let scopedEmpty = try Reporting.mergedBaseline(emptyReport, existingEntries: existing, isScoped: true, replace: false)
    #expect(scopedEmpty.total == 2)
    #expect(scopedEmpty.preservedOutOfScope == 2)
    #expect(scopedEmpty.removed == 0)

    // 3. Unscoped run with 0 candidates refuses to wipe non-empty baseline unless --replace-baseline is passed.
    #expect(throws: TMTError.self) {
        _ = try Reporting.mergedBaseline(emptyReport, existingEntries: existing, isScoped: false, replace: false)
    }

    // 4. --replace-baseline allows explicit replacement even with 0 candidates or scoped runs.
    let replacedEmpty = try Reporting.mergedBaseline(emptyReport, existingEntries: existing, isScoped: false, replace: true)
    #expect(replacedEmpty.total == 0)
    #expect(replacedEmpty.removed == 2)

    let replacedScoped = try Reporting.mergedBaseline(scopedGapReport, existingEntries: existing, isScoped: true, replace: true)
    #expect(replacedScoped.total == 1)
    #expect(replacedScoped.preservedOutOfScope == 0)
    #expect(replacedScoped.removed == 1)

    // 5. Unscoped full run where all candidates are killed removes resolved entries.
    let fullKilled = Report(findings: [Finding(c0, .killed, "replayed"), Finding(c1, .killed, "replayed")], stats: RunStats(), elapsedSeconds: 0.1)
    let fullClean = try Reporting.mergedBaseline(fullKilled, existingEntries: existing, isScoped: false, replace: false)
    #expect(fullClean.total == 0)
    #expect(fullClean.removed == 2)

    // 6. Absent existing file with gaps writes cleanly.
    let fresh = try Reporting.mergedBaseline(scopedGapReport, existingEntries: [], isScoped: false, replace: false)
    #expect(fresh.total == 1)
    #expect(fresh.added == 1)
    #expect(fresh.removed == 0)

    // 7. Incomplete verdicts (timeout/error) preserve existing baseline entries and reasons.
    let incompleteReport = Report(findings: [
        Finding(c0, .timeout, "source-replay"),
        Finding(c1, .error, "campaign")
    ], stats: RunStats(), elapsedSeconds: 0.1)
    let keptIncomplete = try Reporting.mergedBaseline(incompleteReport, existingEntries: existing, isScoped: false, replace: false)
    #expect(keptIncomplete.total == 2)
    #expect(keptIncomplete.removed == 0)
    let decodedIncomplete = try JSONDecoder().decode(BaselineDocument.self, from: keptIncomplete.data)
    #expect(decodedIncomplete.entries.first(where: { $0.id == c0.id })?.reason == "keep-in-scope")
    #expect(decodedIncomplete.entries.first(where: { $0.id == c1.id })?.reason == "keep-out-of-scope")

    // 8. Default-profile update preserves --full-only rule entries and legacy unknown-rule entries.
    let fullEntry = BaselineEntry(id: "full-only-id", file: "Sources/A.swift", line: 1, rule: "return-value", before: "x >= 10", after: "false", reason: "full-reason")
    let legacyEntry = BaselineEntry(id: "legacy-unknown-rule-id", file: "", line: 0, rule: "", before: "", after: "", reason: "legacy-reason")
    let partEntry = BaselineEntry(id: "partly-targeted-id", file: "Sources/A.swift", line: 1, rule: "arithmetic-operator", before: "+", after: "*", reason: "part-reason")
    let resolvedEntry = BaselineEntry(id: "resolved-targeted-id", file: "Sources/A.swift", line: 1, rule: "logical-operator", before: "&&", after: "||", reason: "gone")
    // `--full` also lists guards that only stop the program.
    let guardEntry = BaselineEntry(id: "stopping-guard-id", file: "Sources/A.swift", line: 1, rule: "guard-outcome", before: "ok", after: "true", reason: "guard-reason")
    let withFull = existing + [fullEntry, legacyEntry, partEntry, guardEntry, resolvedEntry]
    let defaultUpdate = try Reporting.mergedBaseline(fullKilled, existingEntries: withFull, preservingReasons: [fullEntry.id: "older-reason"], isScoped: false, defaultProfileOnly: true, replace: false)
    #expect(defaultUpdate.total == 4)
    let decodedDefault = try JSONDecoder().decode(BaselineDocument.self, from: defaultUpdate.data)
    #expect(decodedDefault.entries.first(where: { $0.id == "full-only-id" })?.reason == "full-reason")
    #expect(decodedDefault.entries.first(where: { $0.id == "legacy-unknown-rule-id" })?.reason == "legacy-reason")
    #expect(decodedDefault.entries.first(where: { $0.id == "partly-targeted-id" })?.reason == "part-reason")
    #expect(decodedDefault.entries.first(where: { $0.id == "stopping-guard-id" })?.reason == "guard-reason")
}

@Test func linesRejectsSymlinkOutsideProjectAndArithmeticRightOperandIsNotThreshold() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-lines-sec-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Pkg"), withIntermediateDirectories: true)
    let outside = root.appendingPathComponent("Outside.swift")
    try "public func f(_ x: Int) -> Bool { x >= 10 }\n".write(to: outside, atomically: true, encoding: .utf8)
    let symlink = project.appendingPathComponent("Sources/Pkg/Linked.swift")
    try fm.createSymbolicLink(at: symlink, withDestinationURL: outside)

    var config = Configuration(project: project, swift: "/unused")
    config.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
    config.lines = [try SourceLines("Sources/Pkg/Linked.swift:1")]
    #expect(throws: TMTError.self) { _ = try Campaign.preview(config) }

    // Ensure `a >= 10 + 2 ? 1 : 0` does NOT mistakenly treat `10` as the comparison threshold.
    let expr = "func f(_ a: Int) -> Int { a >= 10 + 2 ? 1 : 0 }\n"
    let scanned = try Scanner.scan(file: "Expr.swift", source: expr, full: false)
    #expect(scanned.filter { $0.rule == "integer-threshold" }.isEmpty)
}

@Test func htmlReportShowsFilterCountsAndEmptyState() throws {
    let candidates = try Scanner.scan(file: "Sources/A.swift", source: "func ok(_ x: Int) -> Bool { x >= 10 }", full: false)
    try #require(candidates.count >= 2)
    let report = Report(findings: [
        Finding(candidates[0], .killed, "replayed"),
        Finding(candidates[1], .inputGap, "observed")
    ], stats: RunStats(), elapsedSeconds: 0.2)
    let html = String(decoding: try Reporting.report(report, as: .html), as: UTF8.self)
    #expect(html.contains("All (2)"))
    #expect(html.contains("Gaps only (1)"))
    #expect(html.contains("Incomplete only (0)"))
    #expect(html.contains("Killed only (1)"))
    #expect(html.contains("id=\"tmt-empty-row\""))
    #expect(html.contains("No candidates match the selected filter."))
}

@Test func replaySurvivorsDetailsStaleCandidatesAndAllowsOptInSkip() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-stale-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir.appendingPathComponent("Sources/CheckoutRules"), withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("Sources/CheckoutRules/Eligibility.swift")
    try """
    public func freeShipping(_ subtotal: Int) -> Bool { subtotal >= 5000 }
    public func loyal(_ points: Int) -> Bool { points >= 100 }
    """.write(to: file, atomically: true, encoding: .utf8)

    var baseConfig = Configuration(project: dir, swift: "/unused")
    baseConfig.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
    let initial = try Campaign.preview(baseConfig)
    let report = Report(findings: initial.map { Finding($0, .inputGap, "observed") }, stats: RunStats(), elapsedSeconds: 0.1)
    let reportData = try Reporting.report(report, as: .jsonl)
    let summaries = try Reporting.replayCandidates(reportData)
    #expect(summaries.count == initial.count)

    // Mutate only the loyalty threshold from 100 to 120 so its IDs become stale while freeShipping remains valid.
    try """
    public func freeShipping(_ subtotal: Int) -> Bool { subtotal >= 5000 }
    public func loyal(_ points: Int) -> Bool { points >= 120 }
    """.write(to: file, atomically: true, encoding: .utf8)

    var strictConfig = baseConfig
    strictConfig.replayIDs = Set(summaries.map(\.id))
    strictConfig.replaySummaries = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
    do {
        _ = try Campaign.preview(strictConfig)
        Issue.record("Expected strict replay to fail on stale IDs")
    } catch let error as TMTError {
        #expect(error.description.contains("Sources/CheckoutRules/Eligibility.swift:2"))
        #expect(error.description.contains("--allow-stale-survivors"))
    }

    var relaxedConfig = strictConfig
    relaxedConfig.allowStaleSurvivors = true
    let remaining = try Campaign.preview(relaxedConfig)
    #expect(remaining.count == 4)
    #expect(remaining.allSatisfy { $0.line == 1 })
}

@Test func buildCacheReportsMissReasonAndChangedCategories() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-cache-diag-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Pkg"), withIntermediateDirectories: true)
    try "// swift-tools-version: 6.0\n".write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    let srcFile = project.appendingPathComponent("Sources/Pkg/A.swift")
    try "public let x = 1\n".write(to: srcFile, atomically: true, encoding: .utf8)

    let ws1 = try Workspace(project: project, workspace: project)
    defer { try? ws1.cleanup() }
    let cache = try #require(try BaselineBuildCache(location: cacheDir, workspace: ws1))

    let meta1 = ["sources": "s1", "environment": "e1", "options": "o1"]
    let first = try cache.prepare(ws1, key: "key-1", metadata: meta1)
    #expect(!first.hit)
    #expect(first.missReason == "no-entry")

    try fm.createDirectory(at: first.lane.build, withIntermediateDirectories: true)
    try "artifact".write(to: first.lane.build.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
    try cache.stage(first.lane, key: "key-1", metadata: meta1)
    try cache.publish()

    // Same key hits with nil missReason.
    let second = try cache.prepare(ws1, key: "key-1", metadata: meta1)
    #expect(second.hit)
    #expect(second.missReason == nil)

    // Different environment key reports key-mismatch: environment.
    let meta2 = ["sources": "s1", "environment": "e2", "options": "o1"]
    let third = try cache.prepare(ws1, key: "key-2", metadata: meta2)
    #expect(!third.hit)
    #expect(third.missReason == "key-mismatch: environment")
}

@Test func allSkippedTestSuiteReportsActionableSkipCount() {
    let output = """
    ◇ Test run started.
    ↷ Test skippedOnly() skipped
    ✔ Test run with 1 test in 0 suites passed after 0.001 seconds.
    """
    let parsed = TestResult.parse(CommandResult(code: 0, signal: 0, timedOut: false, output: output))
    #expect(parsed.state == .unconfirmed)
    #expect(parsed.detail.contains("0 runnable tests; 1 skipped."))
}

@Test func swiftPMInventoryUsesIsolatedScratchPath() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-inv-scratch-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let argsFile = root.appendingPathComponent("captured-args.txt")
    let fakeSwift = root.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    printf '%s\\n' "$@" > "\(argsFile.path)"
    printf '{"targets":[{"path":"Sources/Demo","sources":["A.swift"],"type":"library"}]}\\n'
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    let inv = try SwiftPMInventory.load(driver: fakeSwift.path, project: root)
    #expect(inv.paths(includeTestTargets: false) == Set(["Sources/Demo/A.swift"]))
    let args = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
    let scratchIndex = try #require(args.firstIndex(of: "--scratch-path"))
    let scratchPath = args[scratchIndex + 1]
    #expect(!scratchPath.isEmpty)
    #expect(!scratchPath.hasPrefix(root.path))
    // Temporary scratch directory must be cleaned up after describe completes.
    #expect(!fm.fileExists(atPath: scratchPath))
}

