import Foundation
import Testing
@testable import TMTCore

@Test func ignoreDirectivesPrecisionAndDiagnosticsSatisfyPICTMatrix() throws {
    struct Row {
        let form: String
        let placement: String
        let peers: String
    }
    // All 24 rows from docs.local/coverage-ledger/dogfood-v060-ignore.tsv
    let rows: [Row] = [
        Row(form: "unscoped", placement: "same_line", peers: "single"),
        Row(form: "rule_only", placement: "same_line", peers: "multiple_same_rule"),
        Row(form: "rule_after", placement: "same_line", peers: "multiple_same_rule"),
        Row(form: "rule_col", placement: "same_line", peers: "multiple_same_rule"),
        Row(form: "rule_col_after", placement: "standalone_above", peers: "multiple_same_rule"),
        Row(form: "unknown_rule", placement: "same_line", peers: "single"),
        Row(form: "malformed_empty", placement: "same_line", peers: "single"),
        Row(form: "malformed_unclosed", placement: "same_line", peers: "single"),
        Row(form: "rule_only", placement: "unmatched_line", peers: "single"),
        Row(form: "rule_col_after", placement: "same_line", peers: "single"),
        Row(form: "unknown_rule", placement: "unmatched_line", peers: "single"),
        Row(form: "rule_col", placement: "standalone_above", peers: "single"),
        Row(form: "rule_only", placement: "standalone_above", peers: "multiple_same_rule"),
        Row(form: "unscoped", placement: "standalone_above", peers: "multiple_same_rule"),
        Row(form: "unknown_rule", placement: "standalone_above", peers: "multiple_same_rule"),
        Row(form: "malformed_unclosed", placement: "unmatched_line", peers: "single"),
        Row(form: "rule_after", placement: "unmatched_line", peers: "single"),
        Row(form: "rule_col", placement: "unmatched_line", peers: "single"),
        Row(form: "malformed_empty", placement: "unmatched_line", peers: "single"),
        Row(form: "rule_col_after", placement: "unmatched_line", peers: "single"),
        Row(form: "malformed_unclosed", placement: "standalone_above", peers: "multiple_same_rule"),
        Row(form: "malformed_empty", placement: "standalone_above", peers: "multiple_same_rule"),
        Row(form: "unscoped", placement: "unmatched_line", peers: "single"),
        Row(form: "rule_after", placement: "standalone_above", peers: "single"),
    ]

    for row in rows {
        // single: "    if x >= 10 { return true }" -> comparison-boundary at col 10 (after: ">"), condition-constant at col 8 (after: "true"/"false")
        // multiple_same_rule: "    if x >= 10 && y >= 20 { return true }" -> two comparison-boundary sites: col 10 (">") and col 21 (">")
        let stmt = row.peers == "single"
            ? "    if x >= 10 { return true }"
            : "    if x >= 10 && y >= 20 { return true }"
        let directive: String
        switch row.form {
        case "unscoped": directive = "// tmt:ignore all"
        case "rule_only": directive = "// tmt:ignore[comparison-boundary] boundary"
        case "rule_after": directive = "// tmt:ignore[condition-constant:true] only-true"
        case "rule_col": directive = "// tmt:ignore[comparison-boundary@10] first-only"
        case "rule_col_after": directive = "// tmt:ignore[comparison-boundary@10:>] first-gt"
        case "unknown_rule": directive = "// tmt:ignore[comparison-boundry] typo"
        case "malformed_empty": directive = "// tmt:ignore[] empty"
        case "malformed_unclosed": directive = "// tmt:ignore[comparison-boundary unclosed"
        default: fatalError("unexpected form")
        }

        let source: String
        switch row.placement {
        case "same_line":
            source = """
            func check(_ x: Int, _ y: Int) -> Bool {
            \(stmt) \(directive)
                return false
            }
            """
        case "standalone_above":
            source = """
            func check(_ x: Int, _ y: Int) -> Bool {
                \(directive)
            \(stmt)
                return false
            }
            """
        case "unmatched_line":
            source = """
            func check(_ x: Int, _ y: Int) -> Bool {
                \(directive)
                let unused = x
                _ = unused
            \(stmt)
                return false
            }
            """
        default: fatalError("unexpected placement")
        }

        let (candidates, warnings) = try Scanner.scanWithDiagnostics(file: "Check.swift", source: source, full: true)
        let suppressed = candidates.filter { $0.suppression != nil }
        let compBoundaries = candidates.filter { $0.rule == "comparison-boundary" }
        let condConstants = candidates.filter { $0.rule == "condition-constant" }

        if row.form == "unknown_rule" {
            #expect(warnings.contains { $0.contains("Unknown rule 'comparison-boundry'") && $0.contains("Did you mean 'comparison-boundary'?") })
            #expect(suppressed.isEmpty)
        } else if row.form == "malformed_empty" {
            #expect(warnings.contains { $0.contains("Empty rule list in tmt:ignore") })
            #expect(suppressed.isEmpty)
        } else if row.form == "malformed_unclosed" {
            #expect(warnings.contains { $0.contains("Unclosed '[' in tmt:ignore") })
            #expect(suppressed.isEmpty)
        } else if row.placement == "unmatched_line" {
            #expect(warnings.contains { $0.contains("did not match any mutation candidate") })
            #expect(suppressed.isEmpty)
        } else {
            #expect(warnings.isEmpty, "Unexpected warnings for \(row): \(warnings)")
            switch row.form {
            case "unscoped":
                #expect(!suppressed.isEmpty)
                #expect(compBoundaries.allSatisfy { $0.suppression == "all" })
            case "rule_only":
                #expect(compBoundaries.allSatisfy { $0.suppression == "boundary" })
                #expect(condConstants.allSatisfy { $0.suppression == nil })
            case "rule_after":
                let suppressedCond = condConstants.filter { $0.suppression != nil }
                #expect(suppressedCond.count == 1)
                #expect(suppressedCond.first?.after == "true")
                #expect(condConstants.first(where: { $0.after == "false" })?.suppression == nil)
            case "rule_col", "rule_col_after":
                let suppressedBounds = compBoundaries.filter { $0.suppression != nil }
                #expect(suppressedBounds.count == 1)
                #expect(suppressedBounds.first?.column == 10)
                if row.peers == "multiple_same_rule" {
                    #expect(compBoundaries.count == 2)
                    #expect(compBoundaries.first(where: { $0.column != 10 })?.suppression == nil)
                }
            default:
                break
            }
        }
    }

    // Default profile should not warn on full-profile-only rules in tmt:ignore.
    let defaultProfileSrc = """
    func check(_ x: Int) -> Bool {
        // tmt:ignore[condition-constant:true] full-only
        if x >= 10 { return true }
        return false
    }
    """
    let (_, defaultWarnings) = try Scanner.scanWithDiagnostics(file: "Check.swift", source: defaultProfileSrc, full: false)
    #expect(defaultWarnings.isEmpty)

    // Non-ASCII prefix: @col matches UTF-8 byte column strictly (not UTF-16 column).
    let nonAsciiBase = """
    func greet(_ x: Int, _ y: Int) -> Bool {
        let s = "あいう"
        if s.isEmpty || x >= 10 || y >= 20 { return true }
        return false
    }
    """
    let probe = try Scanner.scan(file: "Greet.swift", source: nonAsciiBase, full: false)
    let bounds = probe.filter { $0.rule == "comparison-boundary" }
    try #require(bounds.count == 2)
    let firstCol = bounds[0].column
    let nonAsciiWithIgnore = """
    func greet(_ x: Int, _ y: Int) -> Bool {
        let s = "あいう"
        let prefix = "日本語"; _ = prefix; if x >= 10 && y >= 20 { return true }
        return false
    }
    """
    let probe2 = try Scanner.scan(file: "Greet2.swift", source: nonAsciiWithIgnore, full: false)
    let bounds2 = probe2.filter { $0.rule == "comparison-boundary" }
    try #require(bounds2.count == 2)
    #expect(bounds2[0].column != bounds2[0].utf16Column)
    let targetCol = bounds2[0].column
    let nonAsciiSuppressedSrc = """
    func greet(_ x: Int, _ y: Int) -> Bool {
        let s = "あいう"
        let prefix = "日本語"; _ = prefix; if x >= 10 && y >= 20 { return true } // tmt:ignore[comparison-boundary@\(targetCol)] utf8-only
        return false
    }
    """
    let (nonAsciiCandidates, nonAsciiWarnings) = try Scanner.scanWithDiagnostics(file: "Greet2.swift", source: nonAsciiSuppressedSrc, full: false)
    #expect(nonAsciiWarnings.isEmpty)
    let nonAsciiBounds = nonAsciiCandidates.filter { $0.rule == "comparison-boundary" }
    #expect(nonAsciiBounds.filter { $0.suppression != nil }.count == 1)
    #expect(nonAsciiBounds.first(where: { $0.column == targetCol })?.suppression == "utf8-only")
    _ = firstCol

    // Nested brackets and commas in :after selector (e.g. empty-array:[] and remove-array-element:[2, 3]).
    let bracketSrc = """
    func items() -> [Int] {
        return [1, 2, 3] // tmt:ignore[empty-array:[], remove-array-element:[2, 3]] keep-selected
    }
    """
    let (bracketCandidates, bracketWarnings) = try Scanner.scanWithDiagnostics(file: "Items.swift", source: bracketSrc, full: true)
    #expect(bracketWarnings.isEmpty)
    #expect(bracketCandidates.first(where: { $0.rule == "empty-array" })?.suppression == "keep-selected")
    let removeElems = bracketCandidates.filter { $0.rule == "remove-array-element" }
    #expect(removeElems.count == 3)
    #expect(removeElems.first(where: { $0.after == "[2, 3]" })?.suppression == "keep-selected")
    #expect(removeElems.filter { $0.after != "[2, 3]" }.allSatisfy { $0.suppression == nil })
}

@Test func processRunnerKillGraceExitsCleanlyOrEscalatesToSigkill() throws {
    let dir = FileManager.default.temporaryDirectory
    let runner = ProcessRunner()

    // 1. Process traps SIGTERM and exits cleanly within kill_grace -> sigkillEscalated == false.
    let graceful = try runner.run(
        "/bin/sh",
        ["-c", "trap 'exit 0' TERM; while true; do sleep 1; done"],
        at: dir,
        timeout: 0.15,
        killGrace: 2.0
    )
    #expect(graceful.timedOut == true)
    #expect(graceful.sigkillEscalated == false)

    // 2. Parent exits quickly on SIGTERM while a child in the same group finishes cleanup within kill_grace.
    let marker = dir.appendingPathComponent("tmt-child-cleanup-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: marker) }
    let childGrace = try runner.run(
        "/bin/sh",
        ["-c", "(/bin/sh -c 'trap \"sleep 0.15; touch \\\"\(marker.path)\\\"; exit 0\" TERM; sleep 10') & trap 'exit 0' TERM; while true; do sleep 1; done"],
        at: dir,
        timeout: 0.2,
        killGrace: 2.0
    )
    #expect(childGrace.timedOut == true)
    #expect(childGrace.sigkillEscalated == false)
    #expect(FileManager.default.fileExists(atPath: marker.path))

    // 3. Process ignores SIGTERM -> exceeds kill_grace and escalates to SIGKILL -> sigkillEscalated == true.
    let stubborn = try runner.run(
        "/bin/sh",
        ["-c", "trap '' TERM; while true; do sleep 1; done"],
        at: dir,
        timeout: 0.15,
        killGrace: 0.15
    )
    #expect(stubborn.timedOut == true)
    #expect(stubborn.sigkillEscalated == true)
    #expect(stubborn.signal == SIGKILL)

    // 4. kill_grace == 0 does not mark sigkillEscalated (legacy immediate stop).
    let immediate = try runner.run(
        "/bin/sh",
        ["-c", "while true; do sleep 1; done"],
        at: dir,
        timeout: 0.15,
        killGrace: 0
    )
    #expect(immediate.timedOut == true)
    #expect(immediate.sigkillEscalated == false)
}

@Test func checkpointReportOnlyReconstructsReportAndValidatesFingerprint() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-report-only-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir.appendingPathComponent("Sources/Calc"), withIntermediateDirectories: true)
    try """
    public func isAdult(_ age: Int) -> Bool {
        return age >= 18
    }
    """.write(to: dir.appendingPathComponent("Sources/Calc/Calc.swift"), atomically: true, encoding: .utf8)

    let fakeSwift = dir.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "--version" ]; then
        echo "Swift version 6.0"
        exit 0
    fi
    if [ "$1" = "package" ]; then
        echo '{"targets":[{"name":"Calc","path":"Sources/Calc","sources":["Calc.swift"],"type":"library"}]}'
        exit 0
    fi
    exit 0
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    let checkpointURL = fm.temporaryDirectory.appendingPathComponent("tmt-cp-ro-\(UUID()).jsonl")
    defer { try? fm.removeItem(at: checkpointURL) }

    var config = Configuration(project: dir, swift: fakeSwift.path)
    config.checkpoint = checkpointURL
    config.reportOnly = true

    // 1. Missing checkpoint fails fast.
    #expect(throws: TMTError.self) {
        _ = try Campaign.run(config)
    }

    // 2. Write a matching checkpoint containing 1 of the 4 candidates.
    let candidates = try Campaign.preview(config)
    try #require(candidates.count >= 2)
    let workspace = try Workspace(project: dir, workspace: dir, excludingPaths: [checkpointURL])
    defer { try? workspace.cleanup() }
    let key = try Journal.identity(workspace: workspace, configuration: config, candidates: candidates)
    do {
        let journal = try Journal(url: checkpointURL, key: key, resume: false)
        defer { journal.closeJournal() }
        try journal.record(Finding(candidates[0], .killed, "replayed"))
        // While writer holds exclusive flock, read-only load fails cleanly.
        #expect(throws: TMTError.self) {
            _ = try Journal.loadReadOnly(url: checkpointURL, key: key)
        }
    }

    let report = try Campaign.run(config)
    #expect(report.candidates == candidates.count)
    #expect(report.stats.builds == 0)
    #expect(report.stats.resumed == 1)
    #expect(report.stats.unevaluated == candidates.count - 1)
    #expect(report.findings.first(where: { $0.candidate.id == candidates[0].id })?.status == .killed)
    #expect(report.findings.filter { $0.evidence == "checkpoint-report" }.count == candidates.count - 1)
    #expect(report.exitCode == 3)

    let text = String(decoding: try Reporting.report(report, as: .text), as: UTF8.self)
    #expect(text.contains("Incomplete checkpoint report: \(candidates.count - 1) candidate(s) unevaluated"))

    // 3. Mismatched checkpoint fails fast.
    try "tmt-swift-v1 00000000000000000000000000000000\n".write(to: checkpointURL, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) {
        _ = try Campaign.run(config)
    }
}

@Test func interruptedEvaluationPreservesCompletedResultsAndMarksIncomplete() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-interrupt-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir.appendingPathComponent("Sources/Calc"), withIntermediateDirectories: true)
    try """
    public func isAdult(_ age: Int) -> Bool {
        return age >= 18
    }
    """.write(to: dir.appendingPathComponent("Sources/Calc/Calc.swift"), atomically: true, encoding: .utf8)

    let fakeSwift = dir.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "--version" ]; then
        echo "Swift version 6.0"
        exit 0
    fi
    if [ "$1" = "package" ]; then
        echo '{"targets":[{"name":"Calc","path":"Sources/Calc","sources":["Calc.swift"],"type":"library"}]}'
        exit 0
    fi
    exit 0
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    let checkpointURL = fm.temporaryDirectory.appendingPathComponent("tmt-cp-int-\(UUID()).jsonl")
    defer { try? fm.removeItem(at: checkpointURL) }

    var config = Configuration(project: dir, swift: fakeSwift.path)
    config.sourceOnly = true
    config.checkpoint = checkpointURL
    config.resume = true

    let candidates = try Campaign.preview(config)
    try #require(candidates.count >= 2)
    let workspace = try Workspace(project: dir, workspace: dir, excludingPaths: [checkpointURL])
    defer { try? workspace.cleanup() }
    let key = try Journal.identity(workspace: workspace, configuration: config, candidates: candidates)
    do {
        let journal = try Journal(url: checkpointURL, key: key, resume: false)
        defer { journal.closeJournal() }
        try journal.record(Finding(candidates[0], .killed, "replayed"))
    }

    // Verify JSON/text serialization and exitCode when stats.interrupted == true (even if findings are all complete).
    var completeInterruptedStats = RunStats()
    completeInterruptedStats.interrupted = true
    let completeInterrupted = Report(findings: [Finding(candidates[0], .killed, "replayed")],
                                     stats: completeInterruptedStats, elapsedSeconds: 0.5)
    #expect(completeInterrupted.exitCode == 3)

    let findings = [
        Finding(candidates[0], .killed, "replayed"),
        Finding(candidates[1], .error, "interrupted", "Interrupted before evaluation")
    ]
    var stats = RunStats()
    stats.interrupted = true
    stats.unevaluated = 1
    stats.killGraceEscalations = 2
    stats.warnings = ["tmt:ignore at Sources/Calc/Calc.swift:1 did not match any mutation candidate."]
    let report = Report(findings: findings, stats: stats, elapsedSeconds: 1.5)
    #expect(report.exitCode == 3)

    let jsonData = try Reporting.report(report, as: .json)
    let decoded = try JSONDecoder().decode(Report.self, from: jsonData)
    #expect(decoded.stats.interrupted == true)
    #expect(decoded.stats.unevaluated == 1)
    #expect(decoded.stats.killGraceEscalations == 2)
    #expect(decoded.stats.warnings?.count == 1)

    let text = String(decoding: try Reporting.report(report, as: .text), as: UTF8.self)
    #expect(text.contains("Kill-grace SIGKILL escalations 2"))
    #expect(text.contains("Interrupted: 1 candidate(s) unevaluated"))
    #expect(text.contains("Warning: tmt:ignore at Sources/Calc/Calc.swift:1 did not match any mutation candidate."))
}

@Test func baselineTimeoutErrorMentionsTimeoutFlag() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-base-to-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir.appendingPathComponent("Sources/Calc"), withIntermediateDirectories: true)
    try """
    public func isAdult(_ age: Int) -> Bool {
        return age >= 18
    }
    """.write(to: dir.appendingPathComponent("Sources/Calc/Calc.swift"), atomically: true, encoding: .utf8)

    let fakeSwift = dir.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "package" ]; then
        echo '{"targets":[{"name":"Calc","path":"Sources/Calc","sources":["Calc.swift"],"type":"library"}]}'
        exit 0
    fi
    if [ "$1" = "build" ]; then
        sleep 2
        exit 0
    fi
    exit 0
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    var buildConfig = Configuration(project: dir, swift: fakeSwift.path)
    buildConfig.buildTimeout = 0.2
    do {
        _ = try Campaign.run(buildConfig)
        Issue.record("Expected baseline build timeout")
    } catch let error as TMTError {
        #expect(error.description.contains("Baseline build timed out after 0.2s"))
        #expect(error.description.contains("--build-timeout"))
    }

    // Now make build succeed and test time out.
    try """
    #!/bin/sh
    if [ "$1" = "package" ]; then
        echo '{"targets":[{"name":"Calc","path":"Sources/Calc","sources":["Calc.swift"],"type":"library"}]}'
        exit 0
    fi
    if [ "$1" = "build" ]; then
        exit 0
    fi
    if [ "$1" = "test" ]; then
        sleep 2
        exit 0
    fi
    exit 0
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)

    var testConfig = Configuration(project: dir, swift: fakeSwift.path)
    testConfig.timeout = 0.2
    do {
        _ = try Campaign.run(testConfig)
        Issue.record("Expected baseline test timeout")
    } catch let error as TMTError {
        #expect(error.description.contains("Baseline tests timed out after 0.2s"))
        #expect(error.description.contains("--timeout"))
    }
}

@Test func projectSupportSuggestsParentPackageForSubdirectoryAndFile() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-parent-pkg-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let sub = root.appendingPathComponent("Sources/Features/Tags", isDirectory: true)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    try "// swift-tools-version: 6.0\n".write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    let swiftFile = sub.appendingPathComponent("TagFilter.swift")
    try "func ok() -> Bool { true }\n".write(to: swiftFile, atomically: true, encoding: .utf8)

    // 1. Subdirectory inside a SwiftPM package suggests parent + --include (without trailing period).
    let subMsg = ProjectSupport.missingManifestDiagnostic(at: sub, supportsXcode: true)
    #expect(subMsg.contains("This directory is inside a Swift package at"))
    #expect(subMsg.contains("--include 'Sources/Features/Tags/**/*.swift'"))
    #expect(!subMsg.contains("--include 'Sources/Features/Tags/**/*.swift'."))

    // 2. Swift file inside a SwiftPM package suggests parent + --lines (without trailing period).
    do {
        try ProjectSupport.requireSwiftPackageManifest(at: swiftFile)
        Issue.record("Expected error for file path")
    } catch let error as TMTError {
        #expect(error.description.contains("This file is inside a Swift package at"))
        #expect(error.description.contains("--lines Sources/Features/Tags/TagFilter.swift"))
        #expect(!error.description.contains("--lines Sources/Features/Tags/TagFilter.swift."))
    }
}

@Test func projectConfigIncludesVersionOnUnknownKeyAndParsesKillGrace() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-cfg-v060-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let unknownCfg = dir.appendingPathComponent("unknown.toml")
    try "future_option = true\n".write(to: unknownCfg, atomically: true, encoding: .utf8)
    do {
        _ = try ProjectConfig.load(from: unknownCfg)
        Issue.record("Expected unknown key error")
    } catch let error as TMTError {
        #expect(error.description.contains("Unknown configuration key: 'future_option'"))
        #expect(error.description.contains("targeted-mutation-swift \(TMTVersion.current)"))
    }

    let okCfg = dir.appendingPathComponent("ok.toml")
    try "kill_grace = 15.5\n".write(to: okCfg, atomically: true, encoding: .utf8)
    #expect(try ProjectConfig.load(from: okCfg).killGrace == 15.5)

    let zeroCfg = dir.appendingPathComponent("zero.toml")
    try "kill_grace = 0\n".write(to: zeroCfg, atomically: true, encoding: .utf8)
    #expect(try ProjectConfig.load(from: zeroCfg).killGrace == 0)

    let tooHighCfg = dir.appendingPathComponent("high.toml")
    try "kill_grace = 301\n".write(to: tooHighCfg, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: tooHighCfg) }

    let negativeCfg = dir.appendingPathComponent("neg.toml")
    try "kill_grace = -1\n".write(to: negativeCfg, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: negativeCfg) }
}

@Test func testResultParseIncludesExitSignalAndLastTestDiagnostics() {
    // 1. Crashed with SIGABRT after starting a test.
    let crashOutput = """
    Test Suite 'All tests' started at 2026-11-29
    Test Case '-[DemoTests.MathTests testDivide]' started.
    Fatal error: Division by zero
    """
    let crash = TestResult.parse(CommandResult(code: 0, signal: SIGABRT, timedOut: false, output: crashOutput))
    #expect(crash.state == .crashed)
    #expect(crash.detail.contains("signal=\(SIGABRT) (SIGABRT)"))
    #expect(crash.detail.contains("lastTest=-[DemoTests.MathTests testDivide]"))

    // 2. Timed out with SIGKILL escalation during Swift Testing test.
    let timeoutOutput = """
    ◇ Test run started.
    ◇ Test slowLoop() started.
    """
    let timeout = TestResult.parse(CommandResult(code: 0, signal: SIGKILL, timedOut: true, output: timeoutOutput, sigkillEscalated: true))
    #expect(timeout.state == .timedOut)
    #expect(timeout.detail.contains("timedOut=true"))
    #expect(timeout.detail.contains("signal=\(SIGKILL) (SIGKILL)"))
    #expect(timeout.detail.contains("sigkillEscalated=true"))
    #expect(timeout.detail.contains("lastTest=slowLoop()"))

    // 3. Unconfirmed non-zero exit before suite start.
    let unconfirmed = TestResult.parse(CommandResult(code: 42, signal: 0, timedOut: false, output: "dyld: symbol not found"))
    #expect(unconfirmed.state == .unconfirmed)
    #expect(unconfirmed.detail.contains("exit=42"))
}

@Test func unreachedDetailExplainsObservedOnlyAndReplayFlags() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-unreached-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: dir.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"]),
        ]
    )
    """.write(to: dir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try """
    public func reached(_ x: Int) -> Bool {
        return x >= 10
    }
    public func unreachedHelper(_ x: Int) -> Bool {
        return x >= 20
    }
    """.write(to: dir.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)
    try """
    import Demo
    import XCTest
    final class DemoTests: XCTestCase {
        func testReached() {
            XCTAssertTrue(reached(10))
            XCTAssertFalse(reached(9))
        }
    }
    """.write(to: dir.appendingPathComponent("Tests/DemoTests/DemoTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swiftDriver = "/usr/bin/swift"
    #else
    let swiftDriver = "swift"
    #endif
    var config = Configuration(project: dir, swift: swiftDriver)
    config.deterministic = true
    let report = try Campaign.run(config)
    let unreached = report.findings.filter { $0.status == .unreached }
    #expect(!unreached.isEmpty)
    for finding in unreached {
        #expect(finding.evidence == "observed")
        #expect(finding.detail?.contains("observed only; not replayed") == true)
        #expect(finding.detail?.contains("--conventional") == true)
        #expect(finding.detail?.contains("--audit") == true)
    }
}

