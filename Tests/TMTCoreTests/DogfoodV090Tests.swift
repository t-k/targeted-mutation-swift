import Foundation
import Testing
@testable import TMTCore

private func makeV090Candidate(
    id: String,
    file: String = "Sources/App/Calc.swift",
    line: Int = 10,
    column: Int = 12,
    rule: String = "comparison-boundary",
    before: String = ">=",
    after: String = ">",
    suggestion: String? = "XCTAssertTrue(f(10))",
    suppression: String? = nil,
    expression: String? = "x >= 10",
    likelyEquivalent: String? = nil
) -> Candidate {
    Candidate(
        id: id,
        file: file,
        line: line,
        column: column,
        utf16Column: column,
        endLine: line,
        endUTF16Column: column + before.count,
        rule: rule,
        before: before,
        after: after,
        suggestion: suggestion,
        suppression: suppression,
        expression: expression,
        likelyEquivalent: likelyEquivalent,
        start: 0,
        end: before.utf8.count,
        schema: nil
    )
}

@Test func ignoreNaturalAliasesSatisfyPICTMatrix() throws {
    // Covers PICT matrix docs.local/coverage-ledger/dogfood-v090-ignore.tsv
    // 1. Exact, diff_arrow (→), diff_ascii (->), unparen, method_dot, method_call, column match/mismatch, rule mismatch
    let sExact = IgnoreSelector(rule: "comparison-boundary", column: nil, after: ">")
    #expect(sExact.matches(rule: "comparison-boundary", column: 16, before: ">=", after: ">"))
    #expect(!sExact.matches(rule: "comparison-negation", column: 16, before: ">=", after: ">"))

    let sDiffArrow = IgnoreSelector(rule: "comparison-boundary", column: 16, after: ">= → >")
    #expect(sDiffArrow.matches(rule: "comparison-boundary", column: 16, before: ">=", after: ">"))
    #expect(!sDiffArrow.matches(rule: "comparison-boundary", column: 20, before: ">=", after: ">"))
    #expect(!sDiffArrow.matches(rule: "comparison-boundary", column: 16, before: ">", after: ">="))

    let sDiffAscii = IgnoreSelector(rule: "comparison-boundary", column: 16, after: ">= -> >")
    #expect(sDiffAscii.matches(rule: "comparison-boundary", column: 16, before: ">=", after: ">"))
    #expect(!sDiffAscii.matches(rule: "comparison-boundary", column: 16, before: "==>", after: ">"))

    let sUnparen = IgnoreSelector(rule: "logical-operand", column: 12, after: "lhs")
    #expect(sUnparen.matches(rule: "logical-operand", column: 12, before: "lhs && rhs", after: "(lhs)"))
    // Must not falsely strip unbalanced parens like "(a) + (b)"
    let sUnbalanced = IgnoreSelector(rule: "arithmetic-operator", column: 12, after: "a) + (b")
    #expect(!sUnbalanced.matches(rule: "arithmetic-operator", column: 12, before: "x", after: "(a) + (b)"))

    let sMethodDot = IgnoreSelector(rule: "method-alternative", column: nil, after: ".ceil")
    #expect(sMethodDot.matches(rule: "method-alternative", column: 20, before: "floor", after: "ceil"))
    let sMethodCall = IgnoreSelector(rule: "method-alternative", column: nil, after: "ceil()")
    #expect(sMethodCall.matches(rule: "method-alternative", column: 20, before: "floor", after: "ceil"))
    #expect(!sMethodCall.matches(rule: "comparison-boundary", column: 20, before: "floor", after: "ceil"))

    // End-to-end scanner test with diff notation and unparenthesized alias
    let source = """
    func check(_ a: Int, _ b: Bool, _ c: Bool) -> Bool {
        // tmt:ignore[comparison-boundary:>= -> >] diff alias
        let ok = a >= 10
        // tmt:ignore[logical-operand:b] unparen alias
        return ok && b && c
    }
    """
    let (candidates, warnings) = try Scanner.scanWithDiagnostics(file: "Sources/A.swift", source: source, full: true)
    let boundary = try #require(candidates.first { $0.rule == "comparison-boundary" && $0.after == ">" })
    #expect(boundary.suppression == "diff alias")
    let negation = try #require(candidates.first { $0.rule == "comparison-negation" })
    #expect(negation.suppression == nil)
    #expect(warnings.allSatisfy { !$0.contains("line 2") })
}

@Test func unusedIgnoreWarningListsAvailableSelectors() throws {
    let source = """
    func eligible(_ age: Int) -> Bool {
        // tmt:ignore[comparison-boundary:<] wrong replacement
        return age >= 18
    }
    """
    let (_, warnings) = try Scanner.scanWithDiagnostics(file: "Sources/A.swift", source: source, full: false)
    let warning = try #require(warnings.first { $0.contains("did not match any mutation candidate") })
    #expect(warning.contains("available on line 3:"))
    #expect(warning.contains("comparison-boundary@"))
    #expect(warning.contains(":>"))
}

@Test func likelyEquivalentDetectsClampsRejectsOffsetsAndPreservesID() throws {
    let source = """
    func clampTernary(_ x: Int) -> Int {
        return x < 0 ? 0 : x
    }
    func zeroDiffTernary(_ renewals: Int, _ max: Int) -> Int {
        return renewals >= max ? 0 : max - renewals
    }
    func zeroDiffIf(_ days: Int, _ grace: Int) -> Int {
        if days <= grace { return 0 }
        let billable = days - grace
        return billable
    }
    func nonZeroOffsetIf(_ days: Int, _ grace: Int) -> Int {
        if days <= grace { return 0 }
        let billable = days - grace
        return billable + 1
    }
    func clampGuard(_ x: Int, _ limit: Int) -> Int {
        guard x <= limit else { return limit }
        return x
    }
    """
    let candidates = try Scanner.scan(file: "Sources/Clamps.swift", source: source, full: false)
    let clampT = try #require(candidates.first { $0.line == 2 && $0.rule == "comparison-boundary" })
    #expect(clampT.likelyEquivalent?.contains("Boundary clamp") == true)
    #expect(clampT.ignoreComment()?.hasPrefix("// tmt:ignore[comparison-boundary@\(clampT.column):<=]") == true)

    let zeroT = try #require(candidates.first { $0.line == 5 && $0.rule == "comparison-boundary" })
    #expect(zeroT.likelyEquivalent?.contains("Zero-difference boundary") == true)

    let zeroIf = try #require(candidates.first { $0.line == 8 && $0.rule == "comparison-boundary" })
    #expect(zeroIf.likelyEquivalent?.contains("Zero-difference boundary") == true)

    // Astra pitfall: non-zero offset `return billable + 1` is NOT equivalent!
    let offsetIf = try #require(candidates.first { $0.line == 13 && $0.rule == "comparison-boundary" })
    #expect(offsetIf.likelyEquivalent == nil)

    let guardClamp = try #require(candidates.first { $0.line == 18 && $0.rule == "comparison-boundary" })
    #expect(guardClamp.likelyEquivalent?.contains("Boundary clamp") == true)
}

@Test func comparisonExpressionMetadataPreservesIDAndBaselineCompat() throws {
    let source = """
    public func isAdult(_ age: Int) -> Bool {
        return age >= 18
    }
    """
    let candidates = try Scanner.scan(file: "Sources/Age.swift", source: source, full: false)
    let boundary = try #require(candidates.first { $0.rule == "comparison-boundary" })
    #expect(boundary.expression == "age >= 18")

    // Baseline round-trip with comparison metadata and legacy JSON without comparison field
    let finding = Finding(boundary, .inputGap, "observed", "No test exercised 18")
    let report = Report(findings: [finding], stats: RunStats(), elapsedSeconds: 0.1)
    let baselineData = try Reporting.baseline(report)
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v090-base-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let baseFile = tmpDir.appendingPathComponent("baseline.json")
    try baselineData.write(to: baseFile)
    let entries = try Reporting.baselineEntries(from: baseFile)
    #expect(entries.count == 1)
    #expect(entries[0].comparison == "age >= 18")

    // Legacy baseline JSON without `comparison` field must still decode cleanly
    let legacyJSON = """
    {"schema":1,"entries":[{"id":"\(boundary.id)","file":"Sources/Age.swift","line":2,"rule":"comparison-boundary","before":">=","after":">","reason":"legacy"}]}
    """
    let legacyFile = tmpDir.appendingPathComponent("legacy.json")
    try Data(legacyJSON.utf8).write(to: legacyFile)
    let legacyEntries = try Reporting.baselineEntries(from: legacyFile)
    #expect(legacyEntries.count == 1)
    #expect(legacyEntries[0].comparison == nil)
    #expect(legacyEntries[0].reason == "legacy")
}

@Test func textReportAggregatesUnreachedFilesAndSupportsVerboseAndFileSummary() throws {
    let c1 = makeV090Candidate(id: "id-unreached-1", file: "Sources/Untested.swift", line: 10, column: 12)
    let c2 = makeV090Candidate(id: "id-unreached-2", file: "Sources/Untested.swift", line: 20, column: 12)
    let c3 = makeV090Candidate(id: "id-gap-1", file: "Sources/Tested.swift", line: 5, column: 10,
                               likelyEquivalent: "Boundary clamp: when x == 0, both branches evaluate to 0")
    let c4 = makeV090Candidate(id: "id-suppressed-1", file: "Sources/Tested.swift", line: 8, column: 10,
                               suppression: "intentional")
    let findings = [
        Finding(c1, .unreached, "observed", "No test reached"),
        Finding(c2, .unreached, "observed", "No test reached"),
        Finding(c3, .assertionGap, "replayed", "Diverged"),
        Finding(c4, .suppressed, "directive", "intentional")
    ]
    let report = Report(findings: findings, stats: RunStats(), elapsedSeconds: 0.25)

    // Non-verbose text: aggregates Untested.swift, hides suppressed, shows Likely equivalent + Ignore hint, shows Per-file summary
    let text = String(decoding: try Reporting.report(report, as: .text, verbose: false), as: UTF8.self)
    #expect(text.contains("Unreached file: Sources/Untested.swift (2 unreached edits; consider --exclude)"))
    #expect(!text.contains("id-unreached-1"))
    #expect(!text.contains("id-suppressed-1"))
    #expect(text.contains("Expression  x >= 10"))
    #expect(text.contains("Likely equivalent  Boundary clamp"))
    #expect(text.contains("Ignore hint  // tmt:ignore[comparison-boundary@10:>]"))
    #expect(text.contains("Per-file summary:"))
    #expect(text.contains("Sources/Untested.swift  total=2 killed=0 gaps=2 incomplete=0 suppressed=0"))
    #expect(text.contains("Sources/Tested.swift  total=2 killed=0 gaps=1 incomplete=0 suppressed=1"))
    #expect(text.contains("4 candidates in"))

    // Verbose text: expands unreached file and shows suppressed finding
    let verboseText = String(decoding: try Reporting.report(report, as: .text, verbose: true), as: UTF8.self)
    #expect(!verboseText.contains("Unreached file:"))
    #expect(verboseText.contains("id-unreached-1"))
    #expect(verboseText.contains("id-unreached-2"))
    #expect(verboseText.contains("id-suppressed-1"))
}

@Test func markdownReportCoversAllStatesAndListMode() throws {
    let c1 = makeV090Candidate(id: "md-1", file: "Sources/A.swift", line: 3, column: 10,
                               likelyEquivalent: "Zero-difference boundary")
    let c2 = makeV090Candidate(id: "md-2", file: "Sources/B.swift", line: 7, column: 14)
    var stats = RunStats()
    stats.interrupted = true
    stats.unevaluated = 1
    stats.staleReplayIDs = ["stale-1"]
    stats.warnings = ["Test warning"]
    let report = Report(
        findings: [
            Finding(c1, .assertionGap, "replayed", "Diverged"),
            Finding(c2, .error, "interrupted", "Interrupted before evaluation")
        ],
        stats: stats,
        elapsedSeconds: 1.0
    )
    let md = String(decoding: try Reporting.report(report, as: .markdown), as: UTF8.self)
    #expect(md.contains("> **Interrupted:** 1 candidate(s) unevaluated."))
    #expect(md.contains("Skipped stale replay candidates: 1"))
    #expect(md.contains("## Per-File Summary"))
    #expect(md.contains("`Sources/A.swift`"))
    #expect(md.contains("`Sources/B.swift`"))
    #expect(md.contains("Likely equivalent: Zero-difference boundary"))
    #expect(md.contains("## Warnings"))
    #expect(md.contains("- Test warning"))

    // Empty scope reason in markdown
    var emptyStats = RunStats()
    emptyStats.emptyScopeReason = "no candidates matched --since"
    let emptyReport = Report(findings: [], stats: emptyStats, elapsedSeconds: 0.01)
    let emptyMD = String(decoding: try Reporting.report(emptyReport, as: .markdown), as: UTF8.self)
    #expect(emptyMD.contains("No candidates selected: no candidates matched --since"))

    // list --format markdown
    let listMD = String(decoding: try Reporting.candidates([c1, c2], as: .markdown), as: UTF8.self)
    #expect(listMD.contains("# Mutation Candidates (2)"))
    #expect(listMD.contains("`Sources/A.swift:3:10`"))
    #expect(listMD.contains("`x >= 10`"))
}

@Test func explainResolvesPriorityOrderAndFormatsGuidance() throws {
    let c1 = makeV090Candidate(id: "aaaa11112222", file: "Sources/Calc.swift", line: 10, column: 12,
                               rule: "comparison-boundary", before: ">=", after: ">",
                               likelyEquivalent: "Boundary clamp")
    let c2 = makeV090Candidate(id: "aaaa11119999", file: "Sources/Calc.swift", line: 10, column: 12,
                               rule: "comparison-negation", before: ">=", after: "<")
    let c3 = makeV090Candidate(id: "bbbb33334444", file: "Sources/Calc.swift", line: 20, column: 15,
                               rule: "integer-threshold", before: "10", after: "9")
    let report = Report(
        findings: [
            Finding(c1, .assertionGap, "replayed", "Diverged", reachedTests: ["CalcTests.testBoundary"]),
            Finding(c2, .killed, "replayed", nil, failedTests: ["CalcTests.testBasic"]),
            Finding(c3, .inputGap, "observed", "Missing 9")
        ],
        stats: RunStats(),
        elapsedSeconds: 0.5
    )

    // 1. Exact ID match
    let byID = String(decoding: try Reporting.explain(query: "aaaa11112222", in: report), as: UTF8.self)
    #expect(byID.contains("Finding aaaa11112222"))
    #expect(byID.contains("Expression: x >= 10"))
    #expect(byID.contains("Reached tests (1): CalcTests.testBoundary"))
    #expect(byID.contains("Likely equivalent: Boundary clamp"))
    #expect(byID.contains("Ignore hint: // tmt:ignore[comparison-boundary@12:>] Boundary clamp"))

    // 2. Exact site match (unique)
    let bySite = String(decoding: try Reporting.explain(query: "Sources/Calc.swift:20:15", in: report), as: UTF8.self)
    #expect(bySite.contains("Finding bbbb33334444"))

    // 3. Unique line match
    let byLine = String(decoding: try Reporting.explain(query: "Sources/Calc.swift:20", in: report), as: UTF8.self)
    #expect(byLine.contains("Finding bbbb33334444"))

    // 4. Unique prefix match
    let byPrefix = String(decoding: try Reporting.explain(query: "bbbb", in: report), as: UTF8.self)
    #expect(byPrefix.contains("Finding bbbb33334444"))

    // 5. Ambiguous prefix / site throws actionable error
    #expect(throws: TMTError.self) { _ = try Reporting.explain(query: "aaaa1111", in: report) }
    #expect(throws: TMTError.self) { _ = try Reporting.explain(query: "Sources/Calc.swift:10:12", in: report) }

    // 6. Decode from both JSON and JSONL
    let jsonData = try Reporting.report(report, as: .json)
    let decodedJSON = try Reporting.decodeReport(jsonData)
    #expect(decodedJSON.findings.count == 3)

    let jsonlData = try Reporting.report(report, as: .jsonl)
    let decodedJSONL = try Reporting.decodeReport(jsonlData)
    #expect(decodedJSONL.findings.count == 3)
}

@Test func emitTodosWritesSafelySkipsWhenEmptyAndRefusesOverwrite() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v090-todos-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 1. Empty gaps -> skips creating file
    let killed = makeV090Candidate(id: "killed-1")
    let cleanReport = Report(findings: [Finding(killed, .killed, "replayed", nil)], stats: RunStats(), elapsedSeconds: 0.1)
    let emptyDest = tmpDir.appendingPathComponent("EmptyTodos.swift")
    let writtenZero = try Reporting.emitTodos(from: cleanReport, to: emptyDest)
    #expect(writtenZero == 0)
    #expect(!FileManager.default.fileExists(atPath: emptyDest.path))

    // 2. Non-empty gaps -> writes valid XCTest stubs
    let gap = makeV090Candidate(id: "gap-1", likelyEquivalent: "Boundary clamp")
    let gapReport = Report(findings: [Finding(gap, .inputGap, "observed", "Missing boundary")], stats: RunStats(), elapsedSeconds: 0.1)
    let todoDest = tmpDir.appendingPathComponent("GeneratedTodos.swift")
    let writtenOne = try Reporting.emitTodos(from: gapReport, to: todoDest)
    #expect(writtenOne == 1)
    let content = try String(contentsOf: todoDest, encoding: .utf8)
    #expect(content.contains("final class TMTGeneratedTodoTests_GeneratedTodos: XCTestCase"))
    #expect(content.contains("throw XCTSkip(\"TODO: cover comparison-boundary"))
    #expect(content.contains("// Likely equivalent: Boundary clamp"))

    // Distinct destination generates distinct class name (no redeclaration collision)
    let secondDest = tmpDir.appendingPathComponent("SecondTodos.swift")
    #expect(try Reporting.emitTodos(from: gapReport, to: secondDest) == 1)
    let secondContent = try String(contentsOf: secondDest, encoding: .utf8)
    #expect(secondContent.contains("final class TMTGeneratedTodoTests_SecondTodos: XCTestCase"))

    // 3. Existing file -> refuses overwrite
    #expect(throws: TMTError.self) { _ = try Reporting.emitTodos(from: gapReport, to: todoDest) }

    // 4. Existing symlink (even dangling) -> refuses overwrite
    let linkDest = tmpDir.appendingPathComponent("DanglingLink.swift")
    try FileManager.default.createSymbolicLink(atPath: linkDest.path, withDestinationPath: "/nonexistent/target.swift")
    #expect(throws: TMTError.self) { _ = try Reporting.emitTodos(from: gapReport, to: linkDest) }
}

@Test func telemetryProgressIncludesETA() throws {
    final class Box: @unchecked Sendable {
        var lines: [String] = []
    }
    let box = Box()
    let telemetry = Telemetry { box.lines.append($0) }
    telemetry.selected(4, resumed: 0)
    // Sleep slightly so elapsed >= 0.05s triggers ETA
    Thread.sleep(forTimeInterval: 0.06)
    let c1 = makeV090Candidate(id: "eta-1")
    telemetry.complete(Finding(c1, .killed, "replayed", nil))
    #expect(box.lines.contains { $0.contains("Completed 1/4") && $0.contains("ETA ") })
}

@Test func cliExplainStdinAndTypoSuggestionWorkEndToEnd() throws {
    let bin = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(".build/debug/targeted-mutation-swift")
    guard FileManager.default.isExecutableFile(atPath: bin.path) else {
        return
    }

    // 1. CLI typo suggestion
    let typoProc = Process()
    typoProc.executableURL = bin
    typoProc.arguments = ["--formatt", "json"]
    let typoErr = Pipe()
    typoProc.standardError = typoErr
    typoProc.standardOutput = Pipe()
    try typoProc.run()
    typoProc.waitUntilExit()
    #expect(typoProc.terminationStatus == 1)
    let typoText = String(decoding: typoErr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(typoText.contains("Did you mean '--format'?"))

    // 2. CLI explain via stdin pipe
    let c = makeV090Candidate(id: "pipe-id-1234", file: "Sources/Demo.swift", line: 4, column: 12)
    let report = Report(findings: [Finding(c, .inputGap, "observed", "Missing boundary")], stats: RunStats(), elapsedSeconds: 0.1)
    let reportData = try Reporting.report(report, as: .json)

    let expProc = Process()
    expProc.executableURL = bin
    expProc.arguments = ["explain", "pipe-id"]
    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    expProc.standardInput = inPipe
    expProc.standardOutput = outPipe
    expProc.standardError = errPipe
    try expProc.run()
    inPipe.fileHandleForWriting.write(reportData)
    inPipe.fileHandleForWriting.closeFile()
    expProc.waitUntilExit()
    #expect(expProc.terminationStatus == 0)
    let expOut = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(expOut.contains("Finding pipe-id-1234"))
    #expect(expOut.contains("Ignore hint: // tmt:ignore[comparison-boundary@12:>]"))
}

@Test func prRevertPureAdditionUsesAddedOnlyWording() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v090-git-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let runner = ProcessRunner()
    _ = try runner.run("git", ["init"], at: tmpDir, timeout: 10)
    _ = try runner.run("git", ["config", "user.email", "test@example.com"], at: tmpDir, timeout: 10)
    _ = try runner.run("git", ["config", "user.name", "Test"], at: tmpDir, timeout: 10)
    _ = try runner.run("git", ["config", "commit.gpgsign", "false"], at: tmpDir, timeout: 10)
    let srcDir = tmpDir.appendingPathComponent("Sources/Demo")
    try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    let file = srcDir.appendingPathComponent("Added.swift")
    try "func base() -> Int { 1 }\n".write(to: file, atomically: true, encoding: .utf8)
    _ = try runner.run("git", ["add", "."], at: tmpDir, timeout: 10)
    _ = try runner.run("git", ["commit", "-m", "initial"], at: tmpDir, timeout: 10)

    let updated = "func base() -> Int { 1 }\nfunc extra(_ x: Int) -> Bool { x >= 5 }\n"
    try updated.write(to: file, atomically: true, encoding: .utf8)
    let scope = try Scope.changes(since: "HEAD", project: tmpDir,
                                  sources: [SourceFile(path: "Sources/Demo/Added.swift", text: updated)], undo: true)
    let revert = try #require(scope.reverts.first)
    #expect(revert.after.isEmpty)
    #expect(revert.suggestion == "Add a regression test that fails when this newly added hunk is removed.")
}

@Test func reviewFixesLikelyEquivalentRejectsFloatsAndPropertiesAndCompoundExprFolds() throws {
    let source = """
    struct Box {
        var computed: Int { 1 }
        func doubleClamp(_ x: Double) -> Double {
            return x < 0.0 ? 0.0 : x
        }
        func doubleZeroDiff(_ x: Double, _ y: Double) -> Double {
            return x >= y ? 0 : y - x
        }
        func propertyClamp() -> Int {
            return self.computed < 0 ? 0 : self.computed
        }
        func compoundCheck(_ subtotal: Int, _ tax: Int, _ limit: Int) -> Bool {
            return subtotal + tax >= limit
        }
    }
    """
    let candidates = try Scanner.scan(file: "Sources/Edge.swift", source: source, full: false)
    let doubleClamp = try #require(candidates.first { $0.line == 4 && $0.rule == "comparison-boundary" })
    #expect(doubleClamp.likelyEquivalent == nil)
    let doubleZero = try #require(candidates.first { $0.line == 7 && $0.rule == "comparison-boundary" })
    #expect(doubleZero.likelyEquivalent == nil)
    let propClamp = try #require(candidates.first { $0.line == 10 && $0.rule == "comparison-boundary" })
    #expect(propClamp.likelyEquivalent == nil)
    let compound = try #require(candidates.first { $0.line == 13 && $0.rule == "comparison-boundary" })
    #expect(compound.expression == "subtotal + tax >= limit")
}

@Test func reviewFixesIgnoreCommentBracketSafetyCombinedAliasAndMarkdownCode() throws {
    // Combined diff + method alias
    let sMethodDiff = IgnoreSelector(rule: "method-alternative", column: nil, after: "floor → .ceil")
    #expect(sMethodDiff.matches(rule: "method-alternative", column: 10, before: "floor", after: "ceil"))
    let sMethodCallDiff = IgnoreSelector(rule: "method-alternative", column: nil, after: "floor -> ceil()")
    #expect(sMethodCallDiff.matches(rule: "method-alternative", column: 10, before: "floor", after: "ceil"))

    // Balanced brackets like (flags[0]) keep :after; unbalanced brackets return nil so sibling mutants aren't over-suppressed
    let balancedCand = makeV090Candidate(id: "bal-1", rule: "logical-operand", before: "flags[0] && flags[1]", after: "(flags[0])")
    #expect(balancedCand.ignoreComment(reason: "line1\nline2") == "// tmt:ignore[logical-operand@12:(flags[0])] line1 line2")
    let unbalancedCand = makeV090Candidate(id: "brk-1", rule: "ternary-branch", before: "f ? \"a]\" : \"\"", after: "(\"a]\")")
    #expect(unbalancedCand.ignoreComment(reason: "note") == nil)

    // Markdown keeps copy-pasteable ignore hint and handles consecutive backticks cleanly
    let c = makeV090Candidate(id: "md-copy", rule: "comparison-boundary", before: ">=", after: ">",
                              likelyEquivalent: "Boundary clamp")
    let report = Report(findings: [Finding(c, .assertionGap, "replayed", "Diverged")], stats: RunStats(), elapsedSeconds: 0.1)
    let md = String(decoding: try Reporting.report(report, as: .markdown), as: UTF8.self)
    #expect(md.contains("`// tmt:ignore[comparison-boundary@12:>] Boundary clamp`"))

    let backtickCand = makeV090Candidate(id: "md-bt", rule: "comparison-boundary", before: "``", after: "`")
    let btMD = String(decoding: try Reporting.candidates([backtickCand], as: .markdown), as: UTF8.self)
    #expect(btMD.contains("``` `` ```"))
}

@Test func reviewFixesDecodeReportValidationExplainSanitizationAndETASuppressed() throws {
    // 1. Truncated JSONL rejected
    let c1 = makeV090Candidate(id: "j-1")
    let c2 = makeV090Candidate(id: "j-2", line: 12)
    let report = Report(findings: [Finding(c1, .inputGap, "observed", nil), Finding(c2, .killed, "replayed", nil)],
                        stats: RunStats(), elapsedSeconds: 0.1)
    let jsonl = String(decoding: try Reporting.report(report, as: .jsonl), as: UTF8.self)
    let truncated = jsonl.split(separator: "\n").prefix(2).joined(separator: "\n") + "\n"
    #expect(throws: TMTError.self) { _ = try Reporting.decodeReport(Data(truncated.utf8)) }

    // 2. Unsupported schema JSON rejected
    let badSchema = """
    {"schema":99,"evaluation":"complete","candidates":0,"counts":{},"stats":{"builds":0,"mutationReplays":0,"directReplays":0,"sourceRuns":0,"resumed":0,"killGraceExited":0,"killGraceEscalations":0},"findings":[],"elapsedSeconds":0.1}
    """
    #expect(throws: TMTError.self) { _ = try Reporting.decodeReport(Data(badSchema.utf8)) }

    // 3. Duplicate IDs rejected
    let dupReport = Report(findings: [Finding(c1, .inputGap, "observed", nil), Finding(c1, .killed, "replayed", nil)],
                           stats: RunStats(), elapsedSeconds: 0.1)
    let dupData = try Reporting.report(dupReport, as: .json)
    #expect(throws: TMTError.self) { _ = try Reporting.decodeReport(dupData) }

    // 4. Explain sanitizes ANSI escape sequences in candidate ID
    let ansiCand = makeV090Candidate(id: "id-\u{1B}[31mred\u{1B}[0m")
    let ansiReport = Report(findings: [Finding(ansiCand, .inputGap, "observed", nil)], stats: RunStats(), elapsedSeconds: 0.1)
    let explained = String(decoding: try Reporting.explain(query: ansiCand.id, in: ansiReport), as: UTF8.self)
    #expect(!explained.contains("\u{1B}"))
    #expect(explained.contains("Finding id-red"))

    // 5. Telemetry ETA ignores pre-suppressed items (countedForETA: false)
    final class Box: @unchecked Sendable { var lines: [String] = [] }
    let box = Box()
    let telemetry = Telemetry { box.lines.append($0) }
    telemetry.selected(3, resumed: 0)
    Thread.sleep(forTimeInterval: 0.06)
    telemetry.complete(Finding(makeV090Candidate(id: "sup-1"), .suppressed, "directive", "ok"), countedForETA: false)
    #expect(box.lines.last?.contains("ETA ") == false)

    // 6. Malformed single-line JSON with `findings: null` must NOT be accepted as JSONL header
    let malformed = """
    {"schema":1,"candidates":0,"counts":{},"stats":{},"elapsedSeconds":0,"findings":null}
    """
    #expect(throws: TMTError.self) { _ = try Reporting.decodeReport(Data(malformed.utf8)) }
}

@Test func reviewRound2ShadowingDoBlockAndTypealiasRejectLikelyEquivalent() throws {
    let shadowedSource = """
    func innerShadow(_ x: Int) -> Double {
        if true {
            let x: Double = -0.0
            return x < 0 ? 0 : x
        }
        return 0
    }
    func doBlockDiscard(_ x: Int) -> Int {
        do {
            if x < 0 { return 0 }
            x
        }
        return 1
    }
    """
    let cands = try Scanner.scan(file: "Sources/Shadow.swift", source: shadowedSource, full: false)
    let inner = try #require(cands.first { $0.line == 4 && $0.rule == "comparison-boundary" })
    #expect(inner.likelyEquivalent == nil)
    let doDisc = try #require(cands.first { $0.line == 10 && $0.rule == "comparison-boundary" })
    #expect(doDisc.likelyEquivalent == nil)

    let aliasSource = """
    typealias Int = Double
    func aliased(_ x: Int) -> Int {
        return x < 0 ? 0 : x
    }
    """
    let aliasCands = try Scanner.scan(file: "Sources/Alias.swift", source: aliasSource, full: false)
    let aliased = try #require(aliasCands.first { $0.line == 3 && $0.rule == "comparison-boundary" })
    #expect(aliased.likelyEquivalent == nil)
}
