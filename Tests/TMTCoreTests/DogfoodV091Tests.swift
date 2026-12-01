import Foundation
import Testing
@testable import TMTCore

private func makeV091Candidate(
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

private func locateBuiltCLIBinary() -> URL? {
    let fm = FileManager.default
    let testBinDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    var candidates: [URL] = [
        testBinDir.appendingPathComponent("targeted-mutation-swift"),
        testBinDir.deletingLastPathComponent().appendingPathComponent("targeted-mutation-swift")
    ]
    // On macOS, test binaries run inside <products>/<Target>PackageTests.xctest/Contents/MacOS/<bin>.
    // Walk up past any .xctest bundle so custom --scratch-path builds always pick their own CLI binary first.
    var cursor = testBinDir
    for _ in 0..<5 {
        if cursor.pathExtension == "xctest" {
            candidates.insert(cursor.deletingLastPathComponent().appendingPathComponent("targeted-mutation-swift"), at: 0)
            break
        }
        cursor.deleteLastPathComponent()
    }
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    candidates.append(packageRoot.appendingPathComponent(".build/out/Products/Debug/targeted-mutation-swift"))
    candidates.append(packageRoot.appendingPathComponent(".build/debug/targeted-mutation-swift"))
    return candidates.first { fm.isExecutableFile(atPath: $0.path) }
}

@Test func sarifUriEncodingAndValidationSatisfyPICTMatrix() throws {
    // Covers PICT matrix docs.local/coverage-ledger/dogfood-v091-report-uri.tsv
    // Valid relative paths with special characters and combining marks must be percent-encoded per UTF-8 segment.
    #expect(Reporting.sarifRelativeURI("Sources/App/Calc.swift") == "Sources/App/Calc.swift")
    #expect(Reporting.sarifRelativeURI("src/transfer #1.swift") == "src/transfer%20%231.swift")
    #expect(Reporting.sarifRelativeURI("src/a%20b.swift") == "src/a%2520b.swift")
    #expect(Reporting.sarifRelativeURI("src/日本語?q=1.swift") == "src/%E6%97%A5%E6%9C%AC%E8%AA%9E%3Fq%3D1.swift")
    #expect(Reporting.sarifRelativeURI("src/a:b/file.swift") == "src/a%3Ab/file.swift")
    // Combining mark immediately after '/' must still split on UTF-8 '/' rather than merging into one Character.
    #expect(Reporting.sarifRelativeURI("Sources/\u{0301}Calc.swift") == "Sources/%CC%81Calc.swift")

    // Invalid paths must return nil (never silently coerced into relative URIs).
    let invalidPaths = [
        "",
        "/etc/passwd",
        "C:/repo/file.swift",
        "C:file.swift",
        "\\\\server\\share\\file.swift",
        "\\foo\\bar.swift",
        "src\\file.swift",
        "../outside.swift",
        "src/../outside.swift",
        "src/./file.swift",
        "src//file.swift",
        "src/file.swift/",
        "src/a\0b.swift"
    ]
    for bad in invalidPaths {
        #expect(Reporting.sarifRelativeURI(bad) == nil)
    }

    // Mixed valid + invalid-URI findings: SARIF succeeds, omits locations only for invalid URI, preserves valid finding and JSON output.
    let mixedReport = Report(
        findings: [
            Finding(makeV091Candidate(id: "sp-1", file: "Sources/transfer #1/a%20b.swift"), .assertionGap, "replayed"),
            Finding(makeV091Candidate(id: "bad-1", file: "Sources/A\\B.swift"), .assertionGap, "replayed")
        ],
        stats: RunStats(),
        elapsedSeconds: 0.1
    )
    let sarifData = try Reporting.report(mixedReport, as: .sarif)
    let sarifObj = try #require(JSONSerialization.jsonObject(with: sarifData) as? [String: Any])
    let runs = try #require(sarifObj["runs"] as? [[String: Any]])
    let results = try #require(runs.first?["results"] as? [[String: Any]])
    #expect(results.count == 2)

    let validResult = results[0]
    let locations = try #require(validResult["locations"] as? [[String: Any]])
    let phys = try #require(locations.first?["physicalLocation"] as? [String: Any])
    let artifact = try #require(phys["artifactLocation"] as? [String: Any])
    #expect(artifact["uri"] as? String == "Sources/transfer%20%231/a%2520b.swift")

    let invalidResult = results[1]
    #expect(invalidResult["locations"] == nil)
    let fps = try #require(invalidResult["partialFingerprints"] as? [String: String])
    #expect(fps["targetedMutationId/v1"] == "bad-1")
}

@Test func markdownIncludesFindingIDAndHtmlIncludesLikelyEquivalent() throws {
    let equivCand = makeV091Candidate(
        id: "abcdef0123456789abcdef0123456789",
        file: "Sources/App/Clamp.swift",
        line: 22,
        column: 18,
        rule: "comparison-boundary",
        before: ">=",
        after: ">",
        expression: "a >= b",
        likelyEquivalent: "zero-difference clamp"
    )
    let normalCand = makeV091Candidate(
        id: "11112222333344445555666677778888",
        file: "Sources/App/Calc.swift",
        line: 8,
        column: 10,
        rule: "comparison-boundary",
        before: "<",
        after: "<=",
        expression: "x < 0",
        likelyEquivalent: nil
    )
    let report = Report(
        findings: [
            Finding(equivCand, .assertionGap, "replayed", "Observed divergence"),
            Finding(normalCand, .inputGap, "observed", "No distinguishing input")
        ],
        stats: RunStats(),
        elapsedSeconds: 0.25
    )

    let md = String(decoding: try Reporting.report(report, as: .markdown), as: UTF8.self)
    #expect(md.contains("| Location | Status | Rule | Edit | ID | Guidance / Detail |"))
    #expect(md.contains("`abcdef0123456789abcdef0123456789`"))
    #expect(md.contains("`11112222333344445555666677778888`"))
    #expect(md.contains("| Likely-equivalent gaps | 1 |"))

    let explained = String(decoding: try Reporting.explain(query: "abcdef0123456789abcdef0123456789", in: report), as: UTF8.self)
    #expect(explained.contains("Finding abcdef0123456789abcdef0123456789"))
    #expect(explained.contains("Likely equivalent: zero-difference clamp"))

    let html = String(decoding: try Reporting.report(report, as: .html), as: UTF8.self)
    #expect(html.contains("Likely equivalent: zero-difference clamp"))
    #expect(html.contains("// tmt:ignore[comparison-boundary@18:&gt;] zero-difference clamp"))
    #expect(html.contains("Likely Equivalent"))
}

@Test func baselineSkippedReasonRecordedAndRenderedAcrossFormats() throws {
    var stats = RunStats()
    stats.resumed = 3
    stats.baselineSkippedReason = "checkpoint"
    let findings = [
        Finding(makeV091Candidate(id: "k1"), .killed, "replayed"),
        Finding(makeV091Candidate(id: "k2"), .killed, "replayed"),
        Finding(makeV091Candidate(id: "k3"), .killed, "replayed")
    ]
    let report = Report(findings: findings, stats: stats, elapsedSeconds: 0.05)

    let text = String(decoding: try Reporting.report(report, as: .text), as: UTF8.self)
    #expect(text.contains("Baseline skipped (checkpoint)"))
    #expect(text.contains("resumed 3"))

    let md = String(decoding: try Reporting.report(report, as: .markdown), as: UTF8.self)
    #expect(md.contains("| Baseline | skipped (`checkpoint`) |"))
    #expect(md.contains("| Resumed | 3 |"))

    let html = String(decoding: try Reporting.report(report, as: .html), as: UTF8.self)
    #expect(html.contains("Baseline"))
    #expect(html.contains("skipped (checkpoint)"))
    #expect(html.contains("Resumed"))

    let encoded = try Reporting.report(report, as: .json)
    let decoded = try Reporting.decodeReport(encoded)
    #expect(decoded.stats.baselineSkippedReason == "checkpoint")
    #expect(decoded.stats.resumed == 3)
}

@Test func ignoreLikelyEquivalentGatingSatisfiesPICTMatrix() throws {
    // Covers PICT matrix docs.local/coverage-ledger/dogfood-v091-gating.tsv
    let killed = Finding(makeV091Candidate(id: "k1"), .killed, "replayed")
    let killed2 = Finding(makeV091Candidate(id: "k2"), .killed, "replayed")
    let normalGap = Finding(makeV091Candidate(id: "g1"), .assertionGap, "replayed")
    let equivGap = Finding(
        makeV091Candidate(id: "e1", likelyEquivalent: "zero-difference clamp"),
        .assertionGap,
        "replayed"
    )
    let incompleteEquiv = Finding(
        makeV091Candidate(id: "inc1", likelyEquivalent: "zero-difference clamp"),
        .timeout,
        "source-replay",
        "timed out"
    )

    // Default strict behavior: likely-equivalent gap still exits 2 and shows distinct tally.
    let strictEquivOnly = Report(findings: [killed, equivGap], stats: RunStats(), elapsedSeconds: 0.1)
    #expect(strictEquivOnly.exitCode == 2)
    #expect(strictEquivOnly.likelyEquivalentGaps == 1)
    let strictText = String(decoding: try Reporting.report(strictEquivOnly, as: .text), as: UTF8.self)
    #expect(strictText.contains("(1 likely-equivalent)"))

    // Opt-in --ignore-likely-equivalent: equiv_only exits 0 while preserving mutationScore.
    let ignoredEquivOnly = Report(
        findings: [killed, equivGap],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        ignoreLikelyEquivalent: true
    )
    #expect(ignoredEquivOnly.exitCode == 0)
    #expect(ignoredEquivOnly.mutationScore == 50.0)
    #expect(ignoredEquivOnly.gatedMutationScore == 100.0)
    #expect(ignoredEquivOnly.likelyEquivalentGaps == 1)

    // Normal gaps are never ignored.
    let ignoredNormalOnly = Report(
        findings: [killed, normalGap],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        ignoreLikelyEquivalent: true
    )
    #expect(ignoredNormalOnly.exitCode == 2)

    // Mixed gaps: without minScore, normal gap still triggers exit 2.
    let ignoredMixed = Report(
        findings: [killed, normalGap, equivGap],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        ignoreLikelyEquivalent: true
    )
    #expect(ignoredMixed.exitCode == 2)

    // Incomplete verdicts (even when the candidate itself has likelyEquivalent) are NEVER ignored.
    let ignoredWithIncomplete = Report(
        findings: [killed, equivGap, incompleteEquiv],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        ignoreLikelyEquivalent: true
    )
    #expect(ignoredWithIncomplete.exitCode == 3)
    let incJsonRT = try Reporting.decodeReport(try Reporting.report(ignoredWithIncomplete, as: .json))
    #expect(incJsonRT.exitCode == 3)
    #expect(incJsonRT.ignoreLikelyEquivalent == true)
    #expect(incJsonRT.findings.first { $0.status == .timeout }?.candidate.likelyEquivalent == "zero-difference clamp")
    let incJsonlRT = try Reporting.decodeReport(try Reporting.report(ignoredWithIncomplete, as: .jsonl))
    #expect(incJsonlRT.exitCode == 3)
    #expect(incJsonlRT.ignoreLikelyEquivalent == true)
    #expect(incJsonlRT.findings.first { $0.status == .timeout }?.candidate.likelyEquivalent == "zero-difference clamp")

    // Zero likely-equivalent gaps + --min-score + --ignore-likely-equivalent still renders gate score across all 3 formats.
    let noEquivMinScore = Report(
        findings: [killed, normalGap],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        minScore: 60.0,
        ignoreLikelyEquivalent: true
    )
    #expect(noEquivMinScore.exitCode == 2)
    #expect(String(decoding: try Reporting.report(noEquivMinScore, as: .text), as: UTF8.self).contains("score 50.0% (gate 50.0%, min 60.0%)"))
    #expect(String(decoding: try Reporting.report(noEquivMinScore, as: .markdown), as: UTF8.self).contains("50.0% (gate 50.0%, min 60.0%)"))
    #expect(String(decoding: try Reporting.report(noEquivMinScore, as: .html), as: UTF8.self).contains("50.0% (gate 50.0%, min 60.0%)"))

    // Zero-denominator gate (only likely-equivalent gap, ignored with minScore) renders gate N/A across all 3 formats and exits 0.
    let zeroDenomGate = Report(
        findings: [equivGap],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        minScore: 80.0,
        ignoreLikelyEquivalent: true
    )
    #expect(zeroDenomGate.exitCode == 0)
    #expect(String(decoding: try Reporting.report(zeroDenomGate, as: .text), as: UTF8.self).contains("score 0.0% (gate N/A, min 80.0%)"))
    #expect(String(decoding: try Reporting.report(zeroDenomGate, as: .markdown), as: UTF8.self).contains("0.0% (gate N/A, min 80.0%)"))
    #expect(String(decoding: try Reporting.report(zeroDenomGate, as: .html), as: UTF8.self).contains("0.0% (gate N/A, min 80.0%)"))

    // Empty findings with --ignore-likely-equivalent and --min-score also renders score N/A (gate N/A, min ...)
    let emptyGate = Report(findings: [], stats: RunStats(), elapsedSeconds: 0.1, minScore: 80.0, ignoreLikelyEquivalent: true)
    #expect(emptyGate.exitCode == 0)
    #expect(String(decoding: try Reporting.report(emptyGate, as: .text), as: UTF8.self).contains("score N/A (gate N/A, min 80.0%)"))
    #expect(String(decoding: try Reporting.report(emptyGate, as: .markdown), as: UTF8.self).contains("N/A (gate N/A, min 80.0%)"))
    #expect(String(decoding: try Reporting.report(emptyGate, as: .html), as: UTF8.self).contains("N/A (gate N/A, min 80.0%)"))

    // minScore boundary: 2 killed, 1 normal gap, 1 equiv gap => overall score = 50%, gate score = 66.7%.
    let minScoreStrict = Report(
        findings: [killed, killed2, normalGap, equivGap],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        minScore: 60.0,
        ignoreLikelyEquivalent: false
    )
    #expect(minScoreStrict.mutationScore == 50.0)
    #expect(minScoreStrict.exitCode == 2)

    let minScoreIgnored = Report(
        findings: [killed, killed2, normalGap, equivGap],
        stats: RunStats(),
        elapsedSeconds: 0.1,
        minScore: 60.0,
        ignoreLikelyEquivalent: true
    )
    #expect(minScoreIgnored.mutationScore == 50.0)
    #expect(minScoreIgnored.exitCode == 0)

    // Gate score must be explicitly rendered alongside reported score in text, Markdown, and HTML.
    let text = String(decoding: try Reporting.report(minScoreIgnored, as: .text), as: UTF8.self)
    #expect(text.contains("score 50.0% (gate 66.7%, min 60.0%)"))
    let md = String(decoding: try Reporting.report(minScoreIgnored, as: .markdown), as: UTF8.self)
    #expect(md.contains("50.0% (gate 66.7%, min 60.0%)"))
    let html = String(decoding: try Reporting.report(minScoreIgnored, as: .html), as: UTF8.self)
    #expect(html.contains("50.0% (gate 66.7%, min 60.0%)"))

    // JSON & JSONL round-trip preserves ignoreLikelyEquivalent gate behavior.
    let jsonRoundTrip = try Reporting.decodeReport(try Reporting.report(minScoreIgnored, as: .json))
    #expect(jsonRoundTrip.ignoreLikelyEquivalent == true)
    #expect(jsonRoundTrip.exitCode == 0)
    let jsonlRoundTrip = try Reporting.decodeReport(try Reporting.report(minScoreIgnored, as: .jsonl))
    #expect(jsonlRoundTrip.ignoreLikelyEquivalent == true)
    #expect(jsonlRoundTrip.exitCode == 0)
}

@Test func markdownSummaryAndProjectConfigOptionsWorkEndToEnd() throws {
    let f1 = Finding(makeV091Candidate(id: "id-a", file: "Sources/A.swift", likelyEquivalent: "zero-difference clamp"), .assertionGap, "replayed")
    let f2 = Finding(makeV091Candidate(id: "id-b", file: "Sources/B.swift"), .inputGap, "observed")
    let report = Report(findings: [f1, f2], stats: RunStats(), elapsedSeconds: 0.3)

    let summaryMD = String(decoding: try Reporting.report(report, as: .markdown, markdownSummary: true), as: UTF8.self)
    #expect(summaryMD.contains("<details>"))
    #expect(summaryMD.contains("<summary>Per-File Summary (2 files)</summary>"))
    #expect(summaryMD.contains("<summary>Findings (2)</summary>"))
    #expect(summaryMD.contains("</details>"))
    #expect(summaryMD.contains("`id-a`"))

    let fullMD = String(decoding: try Reporting.report(report, as: .markdown, markdownSummary: false), as: UTF8.self)
    #expect(!fullMD.contains("<details>"))

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v091-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let tomlURL = tmp.appendingPathComponent("tmt.toml")
    try """
    ignore_likely_equivalent = true
    markdown_summary = true
    """.write(to: tomlURL, atomically: true, encoding: .utf8)
    let tomlCfg = try ProjectConfig.load(from: tomlURL)
    #expect(tomlCfg.ignoreLikelyEquivalent == true)
    #expect(tomlCfg.markdownSummary == true)

    let jsonURL = tmp.appendingPathComponent("tmt.json")
    try """
    {
      "ignore_likely_equivalent": true,
      "markdown_summary": true
    }
    """.write(to: jsonURL, atomically: true, encoding: .utf8)
    let jsonCfg = try ProjectConfig.load(from: jsonURL)
    #expect(jsonCfg.ignoreLikelyEquivalent == true)
    #expect(jsonCfg.markdownSummary == true)
}

@Test func campaignBaselineSkippedAndCLIOptionParsingWorkEndToEnd() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v091-e2e-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Sources/Mini"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Tests/MiniTests"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    try """
    // swift-tools-version: 5.9
    import PackageDescription
    let package = Package(
        name: "Mini",
        targets: [
            .target(name: "Mini"),
            .testTarget(name: "MiniTests", dependencies: ["Mini"])
        ]
    )
    """.write(to: tmp.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    // Unsuppressed likely-equivalent boundary clamp: x < 0 ? 0 : x (x < 0 -> x <= 0 is equivalent at x == 0).
    try """
    public func clampZero(_ x: Int) -> Int {
        return x < 0 ? 0 : x
    }
    """.write(to: tmp.appendingPathComponent("Sources/Mini/Mini.swift"), atomically: true, encoding: .utf8)

    try """
    import XCTest
    @testable import Mini
    final class MiniTests: XCTestCase {
        func testClamp() {
            XCTAssertEqual(clampZero(-1), 0)
            XCTAssertEqual(clampZero(5), 5)
        }
    }
    """.write(to: tmp.appendingPathComponent("Tests/MiniTests/MiniTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swiftPath = "/usr/bin/swift"
    #else
    let swiftPath = "swift"
    #endif

    // 1. Run once with checkpoint to evaluate the single comparison-boundary candidate (likely-equivalent survivor).
    let ckptURL = tmp.appendingPathComponent("ckpt.jsonl")
    var runConfig = Configuration(project: tmp, swift: swiftPath)
    runConfig.rules = ["comparison-boundary"]
    runConfig.checkpoint = ckptURL
    let firstReport = try Campaign.run(runConfig)
    #expect(firstReport.candidates == 1)
    #expect(firstReport.likelyEquivalentGaps == 1)
    #expect(firstReport.exitCode == 2)
    #expect(firstReport.stats.baselineSkippedReason == nil)

    // 2. Resume from checkpoint: 0 builds, resumed == 1, baselineSkippedReason == "checkpoint"
    var resumeConfig = runConfig
    resumeConfig.resume = true
    let resumedReport = try Campaign.run(resumeConfig)
    #expect(resumedReport.stats.builds == 0)
    #expect(resumedReport.stats.resumed == 1)
    #expect(resumedReport.stats.baselineSkippedReason == "checkpoint")
    #expect(resumedReport.exitCode == 2)

    // 3. --report-only -> baselineSkippedReason == "report-only"
    var reportOnlyConfig = Configuration(project: tmp, swift: swiftPath)
    reportOnlyConfig.rules = ["comparison-boundary"]
    reportOnlyConfig.checkpoint = ckptURL
    reportOnlyConfig.reportOnly = true
    let roReport = try Campaign.run(reportOnlyConfig)
    #expect(roReport.stats.builds == 0)
    #expect(roReport.stats.baselineSkippedReason == "report-only")

    // 4. 0 candidates selected -> baselineSkippedReason == "no-candidates"
    var emptyConfig = Configuration(project: tmp, swift: swiftPath)
    emptyConfig.excludes = ["Sources/**"]
    let emptyReport = try Campaign.run(emptyConfig)
    #expect(emptyReport.candidates == 0)
    #expect(emptyReport.stats.builds == 0)
    #expect(emptyReport.stats.baselineSkippedReason == "no-candidates")

    // 5. CLI end-to-end (using checkpoint so it is fast):
    //    - default exits 2 on the likely-equivalent gap
    //    - --ignore-likely-equivalent --markdown-summary exits 0 and emits <details> + Finding ID + Baseline skipped
    let bin = try #require(locateBuiltCLIBinary(), "Built targeted-mutation-swift CLI binary must exist for E2E test")

    func runCLI(_ args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    let cliCkptURL = tmp.appendingPathComponent("cli-ckpt.jsonl")
    let strictCLI = try runCLI([
        tmp.path, "--swift", swiftPath, "--rule", "comparison-boundary",
        "--checkpoint", cliCkptURL.path, "--format", "markdown"
    ])
    #expect(strictCLI.status == 2, "stderr: \(strictCLI.stderr)")
    #expect(strictCLI.stdout.contains("| Likely-equivalent gaps | 1 |"))
    #expect(!strictCLI.stdout.contains("<details>"))

    let ignoredCLI = try runCLI([
        tmp.path, "--swift", swiftPath, "--rule", "comparison-boundary",
        "--checkpoint", cliCkptURL.path, "--resume", "--format", "markdown",
        "--markdown-summary", "--ignore-likely-equivalent"
    ])
    #expect(ignoredCLI.status == 0, "stderr: \(ignoredCLI.stderr)")
    #expect(ignoredCLI.stdout.contains("<details>"))
    #expect(ignoredCLI.stdout.contains("<summary>Findings (1)</summary>"))
    #expect(ignoredCLI.stdout.contains("| Baseline | skipped (`checkpoint`) |"))
    #expect(ignoredCLI.stdout.contains("| Resumed | 1 |"))

    // 6. All suppressed vs mixed checkpoint+suppressed
    try """
    public func clampZero(_ x: Int) -> Int {
        // tmt:ignore suppressed clamp
        return x < 0 ? 0 : x
    }
    """.write(to: tmp.appendingPathComponent("Sources/Mini/Mini.swift"), atomically: true, encoding: .utf8)
    var supConfig = Configuration(project: tmp, swift: swiftPath)
    supConfig.rules = ["comparison-boundary"]
    let supReport = try Campaign.run(supConfig)
    #expect(supReport.stats.builds == 0)
    #expect(supReport.stats.baselineSkippedReason == "suppressed")
    #expect(supReport.exitCode == 0)
}
