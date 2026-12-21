import Foundation
import Testing
@testable import TMTCore

private func v095SwiftDriver() -> String {
    if let env = ProcessInfo.processInfo.environment["TMT_SWIFT_DRIVER"], !env.isEmpty {
        return env
    }
    #if os(macOS)
    return "/usr/bin/swift"
    #else
    return "swift"
    #endif
}

private func v095CreateTempPackage(sources: [String: String], tests: [String: String] = [:]) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v095-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let manifest = """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"]),
        ]
    )
    """
    try manifest.write(to: dir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    for (rel, body) in sources {
        let url = dir.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: url, atomically: true, encoding: .utf8)
    }
    let testFiles = tests.isEmpty ? [
        "Tests/DemoTests/DemoTests.swift": """
        import XCTest
        @testable import Demo
        final class DemoTests: XCTestCase {
            func testSmoke() { XCTAssertTrue(true) }
        }
        """
    ] : tests
    for (rel, body) in testFiles {
        let url = dir.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: url, atomically: true, encoding: .utf8)
    }
    return dir
}

private func v095Run(_ executable: String, _ args: [String], at dir: URL) throws -> CommandResult {
    try ProcessRunner().run(executable, args, at: dir, timeout: 30)
}

@Test func gitDiffRespectsBinaryAndNoDiffAttributesAndDetectsChanges() throws {
    for attr in ["none", "*.swift binary\n", "*.swift -diff\n"] {
        let dir = try v095CreateTempPackage(sources: [
            "Sources/Demo/Calc.swift": "public func eligible(_ age: Int) -> Bool {\n    return age >= 18\n}\n"
        ])
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(try v095Run("git", ["init", "-q"], at: dir).success)
        #expect(try v095Run("git", ["config", "user.email", "test@example.com"], at: dir).success)
        #expect(try v095Run("git", ["config", "user.name", "Tester"], at: dir).success)
        #expect(try v095Run("git", ["config", "commit.gpgsign", "false"], at: dir).success)
        if attr != "none" {
            try attr.write(to: dir.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        }
        #expect(try v095Run("git", ["add", "."], at: dir).success)
        #expect(try v095Run("git", ["commit", "-q", "-m", "initial"], at: dir).success)

        // Modify threshold line after commit.
        let modified = "public func eligible(_ age: Int) -> Bool {\n    return age >= 21\n}\n"
        try modified.write(to: dir.appendingPathComponent("Sources/Demo/Calc.swift"), atomically: true, encoding: .utf8)

        var config = Configuration(project: dir, swift: v095SwiftDriver())
        config.since = "HEAD"
        config.undoChanges = true
        let preview = try Campaign.previewDetails(config)
        #expect(!preview.candidates.isEmpty, "Expected changed lines to be detected with gitattributes='\(attr)'")
        #expect(preview.candidates.contains { $0.file == "Sources/Demo/Calc.swift" && $0.line == 2 && $0.rule == "comparison-boundary" })
        let revert = try #require(preview.candidates.first { $0.rule == "pr-revert" })
        #expect(revert.before.contains("age >= 21"))
        #expect(revert.after.contains("age >= 18"))

        // Mode-only change (no content change) must not fail or produce false hunks.
        #expect(try v095Run("git", ["checkout", "--", "Sources/Demo/Calc.swift"], at: dir).success)
        #expect(try v095Run("chmod", ["+x", "Sources/Demo/Calc.swift"], at: dir).success)
        let modeOnlyPreview = try Campaign.previewDetails(config)
        #expect(modeOnlyPreview.candidates.isEmpty)
    }
}

@Test func scopeValidationRejectsExcludedLinesWarnsUnmatchedIncludesAndFullRules() throws {
    let dir = try v095CreateTempPackage(sources: [
        "Sources/Demo/Alpha.swift": "public func alpha(_ x: Int) -> Bool { x >= 5 }\n",
        "Sources/Demo/Beta.swift": "public func beta(_ x: Int) -> Bool { x < 10 }\n",
    ])
    defer { try? FileManager.default.removeItem(at: dir) }

    let swift = v095SwiftDriver()
    // 1. --lines pointing to an excluded file or Tests/ file must fail with scope diagnostic instead of silently dropping it.
    var excludedLinesConfig = Configuration(project: dir, swift: swift)
    excludedLinesConfig.excludes = ["Sources/Demo/Beta.swift"]
    excludedLinesConfig.lines = [try SourceLines("Sources/Demo/Beta.swift:1")]
    do {
        _ = try Campaign.previewDetails(excludedLinesConfig)
        Issue.record("Expected scope error for excluded --lines file")
    } catch let error as TMTError {
        #expect(error.description.contains("outside discovered mutation scope"))
        #expect(error.description.contains("Sources/Demo/Beta.swift"))
    }

    var testFileLinesConfig = Configuration(project: dir, swift: swift)
    testFileLinesConfig.lines = [try SourceLines("Tests/DemoTests/DemoTests.swift:1")]
    do {
        _ = try Campaign.previewDetails(testFileLinesConfig)
        Issue.record("Expected scope error for Tests/ --lines file")
    } catch let error as TMTError {
        #expect(error.description.contains("outside discovered mutation scope"))
        #expect(error.description.contains("Tests/DemoTests/DemoTests.swift"))
    }

    // 1b. Empty replay still validates --lines scope.
    var emptyReplayExcludedLines = excludedLinesConfig
    emptyReplayExcludedLines.replayIDs = []
    do {
        _ = try Campaign.previewDetails(emptyReplayExcludedLines)
        Issue.record("Expected scope error for excluded --lines file during empty replay")
    } catch let error as TMTError {
        #expect(error.description.contains("outside discovered mutation scope"))
        #expect(error.description.contains("Sources/Demo/Beta.swift"))
    }

    // 1c. Replay capabilities report profile == "full" even without --full flag.
    var replayCapsConfig = Configuration(project: dir, swift: swift)
    replayCapsConfig.replayIDs = ["dummy-id"]
    #expect(Campaign.capabilities(for: replayCapsConfig).profile == "full")

    // 2. Partial unmatched --include emits a warning while keeping matched candidates.
    var partialIncludeConfig = Configuration(project: dir, swift: swift)
    partialIncludeConfig.includes = ["Sources/Demo/Alpha.swift", "Sources/Demo/Typo.swift"]
    let partialPreview = try Campaign.previewDetails(partialIncludeConfig)
    #expect(!partialPreview.candidates.isEmpty)
    #expect(partialPreview.candidates.allSatisfy { $0.file == "Sources/Demo/Alpha.swift" })
    #expect(partialPreview.warnings.contains { $0.contains("--include pattern 'Sources/Demo/Typo.swift' matched no source files") })

    // 3. All unmatched --include fails immediately regardless of --fail-on-empty; matched-then-excluded preserves emptyScopeReason.
    var allMissIncludeConfig = Configuration(project: dir, swift: swift)
    allMissIncludeConfig.includes = ["Sources/Demo/DoesNotExist.swift"]
    do {
        _ = try Campaign.previewDetails(allMissIncludeConfig)
        Issue.record("Expected scope error for unmatched --include")
    } catch let error as TMTError {
        #expect(error.description.contains("--include matched no Swift source files"))
    }
    var excludedIncludeConfig = Configuration(project: dir, swift: swift)
    excludedIncludeConfig.includes = ["Sources/Demo/Alpha.swift"]
    excludedIncludeConfig.excludes = ["Sources/Demo/Alpha.swift"]
    let excludedIncludePreview = try Campaign.previewDetails(excludedIncludeConfig)
    #expect(excludedIncludePreview.candidates.isEmpty)
    #expect(excludedIncludePreview.emptyScopeReason == "no source files matched --include/--exclude")

    // 4. Specifying a --full-only rule without --full warns clearly; with --full no warning.
    var defaultProfileFullRule = Configuration(project: dir, swift: swift)
    defaultProfileFullRule.rules = ["empty-block"]
    let fullRuleWarn = try Campaign.previewDetails(defaultProfileFullRule)
    #expect(fullRuleWarn.warnings.contains { $0.contains("Rule 'empty-block' requires --full") })

    var fullProfileFullRule = defaultProfileFullRule
    fullProfileFullRule.full = true
    let fullRuleClean = try Campaign.previewDetails(fullProfileFullRule)
    #expect(!fullRuleClean.warnings.contains { $0.contains("Rule 'empty-block' requires --full") })

    // 5. Specifying pr-revert without --since / --undo-changes warns clearly (even with replayIDs).
    var revertRuleOnly = Configuration(project: dir, swift: swift)
    revertRuleOnly.rules = ["pr-revert"]
    let revertWarn = try Campaign.previewDetails(revertRuleOnly)
    #expect(revertWarn.warnings.contains { $0.contains("Rule 'pr-revert' requires --since and --undo-changes") })

    // 6. Configuration.isScoped treats --filter as scoped to protect out-of-scope baseline entries.
    var filterConfig = Configuration(project: dir, swift: swift)
    #expect(!filterConfig.isScoped)
    filterConfig.filter = "DemoTests/testSmoke"
    #expect(filterConfig.isScoped)
}

@Test func markdownAndJsonReportSelfContainmentAndExplainSingleLineJSONL() throws {
    let candidate = Candidate(
        id: "abc1234567890def",
        file: "Sources/Demo/Calc.swift",
        line: 2,
        column: 16,
        utf16Column: 16,
        endLine: 2,
        endUTF16Column: 18,
        rule: "comparison-boundary",
        before: ">=",
        after: ">",
        suggestion: "Test boundary age == 18",
        suppression: nil,
        expression: "age >= 18",
        likelyEquivalent: nil,
        start: 40,
        end: 42,
        schema: nil
    )

    // 1. Markdown for empty scope must NOT claim "No unsuppressed test gaps or incomplete verdicts."
    var emptyStats = RunStats()
    emptyStats.emptyScopeReason = "no candidates matched --since"
    let emptyReport = Report(findings: [], stats: emptyStats, elapsedSeconds: 0.1)
    let emptyMd = String(decoding: try Reporting.report(emptyReport, as: .markdown), as: UTF8.self)
    #expect(emptyMd.contains("No candidates selected: no candidates matched --since"))
    #expect(!emptyMd.contains("No unsuppressed test gaps or incomplete verdicts."))

    // 2. Markdown for incomplete report with no actionable findings must NOT claim clean pass.
    var incStats = RunStats()
    incStats.interrupted = true
    incStats.unevaluated = 2
    let incReport = Report(findings: [Finding(candidate, .killed, "replayed")], stats: incStats, elapsedSeconds: 0.2, evaluation: "incomplete")
    let incMd = String(decoding: try Reporting.report(incReport, as: .markdown), as: UTF8.self)
    #expect(incMd.contains("Evaluation incomplete"))
    #expect(!incMd.contains("No unsuppressed test gaps or incomplete verdicts."))

    // 3. Report JSON encodes `exitCode` and extended `capabilities` (`profile`, `timeoutAsKilled`).
    let caps = ReportCapabilities(
        runner: "swiftpm",
        profile: "full",
        sharedSchema: true,
        operandRecording: true,
        thresholdSynthesis: false,
        reachability: "site",
        audit: false,
        auditIgnores: false,
        timeoutAsKilled: true
    )
    let gapFinding = Finding(candidate, .assertionGap, "replayed")
    let gapReport = Report(findings: [gapFinding], stats: RunStats(), elapsedSeconds: 0.5, capabilities: caps)
    let jsonData = try Reporting.report(gapReport, as: .json)
    let jsonObject = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
    #expect((jsonObject["exitCode"] as? Int) == 2)
    let capsObject = try #require(jsonObject["capabilities"] as? [String: Any])
    #expect((capsObject["profile"] as? String) == "full")
    #expect((capsObject["timeoutAsKilled"] as? Bool) == true)

    // 4. Legacy JSON without `exitCode` / `profile` / `timeoutAsKilled` still decodes cleanly.
    var legacyObject = jsonObject
    legacyObject.removeValue(forKey: "exitCode")
    var legacyCaps = capsObject
    legacyCaps.removeValue(forKey: "profile")
    legacyCaps.removeValue(forKey: "timeoutAsKilled")
    legacyObject["capabilities"] = legacyCaps
    let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
    let decodedLegacy = try Reporting.decodeReport(legacyData)
    #expect(decodedLegacy.exitCode == 2)
    #expect(decodedLegacy.capabilities?.profile == nil)
    #expect(decodedLegacy.capabilities?.timeoutAsKilled == nil)

    // 5. decodeExplainReport accepts single Finding JSON line extracted from JSONL and multi-line Findings.
    let jsonlData = try Reporting.report(gapReport, as: .jsonl)
    let jsonlLines = String(decoding: jsonlData, as: UTF8.self).split(separator: "\n")
    #expect(jsonlLines.count == 2)
    let singleFindingLine = Data(jsonlLines[1].utf8)
    // Strict decodeReport still rejects single Finding line.
    #expect(throws: TMTError.self) {
        _ = try Reporting.decodeReport(singleFindingLine)
    }
    // Explain decoder accepts single Finding line and headerless multi-line Findings.
    let explainReport = try Reporting.decodeExplainReport(singleFindingLine)
    #expect(explainReport.findings.count == 1)
    #expect(explainReport.findings[0].candidate.id == candidate.id)

    let candidate2 = Candidate(
        id: "fed0987654321cba",
        file: "Sources\\Demo\\Calc.swift",
        line: 2,
        column: 16,
        utf16Column: 16,
        endLine: 2,
        endUTF16Column: 18,
        rule: "comparison-boundary",
        before: ">=",
        after: ">",
        suggestion: nil,
        suppression: nil,
        expression: "age >= 18",
        likelyEquivalent: nil,
        start: 40,
        end: 42,
        schema: nil
    )
    let gapReport2 = Report(findings: [gapFinding, Finding(candidate2, .assertionGap, "replayed")], stats: RunStats(), elapsedSeconds: 0.5)
    let jsonl2Lines = String(decoding: try Reporting.report(gapReport2, as: .jsonl), as: UTF8.self).split(separator: "\n")
    #expect(jsonl2Lines.count == 3)
    let multiFindingOnly = Data((jsonl2Lines[1] + "\n" + jsonl2Lines[2] + "\n").utf8)
    let decodedMulti = try Reporting.decodeExplainReport(multiFindingOnly)
    #expect(decodedMulti.findings.count == 2)

    // Exact raw match takes precedence over normalized match when both `A/B` and `A\B` coexist.
    let exactPosix = String(decoding: try Reporting.explain(query: "Sources/Demo/Calc.swift:2:16", in: decodedMulti), as: UTF8.self)
    #expect(exactPosix.contains("Finding abc1234567890def"))
    let exactBackslash = String(decoding: try Reporting.explain(query: "Sources\\Demo\\Calc.swift:2:16", in: decodedMulti), as: UTF8.self)
    #expect(exactBackslash.contains("Finding fed0987654321cba"))

    // Duplicate IDs or malformed second line are rejected.
    let dupMulti = Data((jsonl2Lines[1] + "\n" + jsonl2Lines[1] + "\n").utf8)
    #expect(throws: TMTError.self) { _ = try Reporting.decodeExplainReport(dupMulti) }
    let corruptSecond = Data((jsonl2Lines[1] + "\n{not-json\n").utf8)
    #expect(throws: TMTError.self) { _ = try Reporting.decodeExplainReport(corruptSecond) }

    // 6. explain normalizes `./` prefix and Windows `\` path separators when no raw match exists.
    for query in [
        "abc1234567890def",
        "Sources/Demo/Calc.swift:2:16",
        "./Sources/Demo/Calc.swift:2:16",
        "./Sources/Demo/Calc.swift:2",
        "Sources\\Demo\\Calc.swift:2:16",
        "Sources\\Demo\\Calc.swift:2",
    ] {
        let explained = String(decoding: try Reporting.explain(query: query, in: explainReport), as: UTF8.self)
        #expect(explained.contains("Finding abc1234567890def"), "Query failed: \(query)")
    }
}

@Test func streamingFileFingerprintMatchesWholeBufferAndHandlesLargeFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v095-fp-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    func expectedFNV1a(_ data: Data) -> String {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in data { value = (value ^ UInt64(byte)) &* 0x100000001b3 }
        return "\(data.count):\(value)"
    }

    let sizes = [0, 1, 65_535, 65_536, 65_537, 200_000]
    for size in sizes {
        let payload = Data((0..<size).map { UInt8(($0 * 31 + 17) & 0xff) })
        let url = dir.appendingPathComponent("file-\(size).bin")
        try payload.write(to: url)
        let streamed = try Journal.fileFingerprint(at: url)
        #expect(streamed == expectedFNV1a(payload), "Mismatch at size \(size)")
    }
}

@Test func unreachableBoundaryInsideInequalityGuardAndZeroArgConstantLocal() throws {
    // 1. `if a != b { if a >= b ... }` marks inner comparison boundary as likelyEquivalent.
    let nestedIf = """
    func compare(_ a: Int, _ b: Int) -> Int {
        if a != b {
            if a >= b {
                return 1
            }
            return -1
        }
        return 0
    }
    """
    let nestedCandidates = try Scanner.scan(file: "Sources/Demo/Cmp.swift", source: nestedIf, full: false)
    let innerBoundary = try #require(nestedCandidates.first { $0.rule == "comparison-boundary" && $0.before == ">=" })
    #expect(innerBoundary.likelyEquivalent?.contains("a != b") == true)

    // 2. `guard a != b else { return 0 }` followed by `if a < b` marks boundary as likelyEquivalent.
    let guardSource = """
    func compareGuard(_ a: Int, _ b: Int) -> Int {
        guard a != b else { return 0 }
        if a < b {
            return -1
        }
        return 1
    }
    """
    let guardCandidates = try Scanner.scan(file: "Sources/Demo/Guard.swift", source: guardSource, full: false)
    let guardBoundary = try #require(guardCandidates.first { $0.rule == "comparison-boundary" && $0.before == "<" })
    #expect(guardBoundary.likelyEquivalent?.contains("a != b") == true)

    // 3. `else` branch, compound expression, rebinding after guard, and unrelated variable must NOT mark as likelyEquivalent.
    let unrelated = """
    func compareUnrelated(_ a: Int, _ b: Int, _ c: Int) -> Int {
        if a != c {
            if a >= b { return 1 }
        }
        return 0
    }
    """
    let unrelatedCandidates = try Scanner.scan(file: "Sources/Demo/Unrelated.swift", source: unrelated, full: false)
    let unrelatedBoundary = try #require(unrelatedCandidates.first { $0.rule == "comparison-boundary" && $0.before == ">=" })
    #expect(unrelatedBoundary.likelyEquivalent == nil)

    let compound = """
    func compareCompound(_ a: Int, _ b: Int, _ c: Int) -> Bool {
        if b != c {
            return a + b >= c
        }
        return false
    }
    """
    let compoundCandidates = try Scanner.scan(file: "Sources/Demo/Compound.swift", source: compound, full: false)
    let compoundBoundary = try #require(compoundCandidates.first { $0.rule == "comparison-boundary" && $0.before == ">=" })
    #expect(compoundBoundary.likelyEquivalent == nil)
    let compoundReport = Report(findings: [Finding(compoundBoundary, .assertionGap, "replayed")], stats: RunStats(), elapsedSeconds: 0.1, ignoreLikelyEquivalent: true)
    #expect(compoundReport.exitCode == 2)

    let rebound = """
    func compareRebound(_ a: Int, _ b: Int) -> Bool {
        guard a != b else { return false }
        let a: Int = b
        return a >= b
    }
    """
    let reboundCandidates = try Scanner.scan(file: "Sources/Demo/Rebound.swift", source: rebound, full: false)
    let reboundBoundary = try #require(reboundCandidates.first { $0.rule == "comparison-boundary" && $0.before == ">=" })
    #expect(reboundBoundary.likelyEquivalent == nil)

    let elseBranch = """
    func compareElse(_ a: Int, _ b: Int) -> Bool {
        if a != b {
            return false
        } else {
            return a >= b
        }
    }
    """
    let elseCandidates = try Scanner.scan(file: "Sources/Demo/Else.swift", source: elseBranch, full: false)
    let elseBoundary = try #require(elseCandidates.first { $0.rule == "comparison-boundary" && $0.before == ">=" })
    #expect(elseBoundary.likelyEquivalent == nil)

    // 4. Zero-arg function: constant-vs-constant skips integer observation, while dynamic-vs-constant keeps it.
    let zeroArgConst = """
    func constantCheck() -> Bool {
        let x = 10
        return x >= 5
    }
    """
    let zeroArgCandidates = try Scanner.scan(file: "Sources/Demo/Const.swift", source: zeroArgConst, full: false)
    let zeroArgBoundary = try #require(zeroArgCandidates.first { $0.rule == "comparison-boundary" })
    #expect(zeroArgBoundary.schema?.integerParameter == nil)
    #expect(zeroArgBoundary.schema?.threshold == nil)

    let zeroArgDynamic = """
    func dynamicCheck() -> Bool {
        let value = readValue()
        let limit = 5
        return value >= limit
    }
    """
    let zeroArgDynCandidates = try Scanner.scan(file: "Sources/Demo/Dynamic.swift", source: zeroArgDynamic, full: false)
    let zeroArgDynBoundary = try #require(zeroArgDynCandidates.first { $0.rule == "comparison-boundary" })
    #expect(zeroArgDynBoundary.schema?.integerParameter == "value")
    #expect(zeroArgDynBoundary.schema?.rightOperand == "limit")

    let zeroArgCustomPrefix = """
    func customPrefixCheck() -> Bool {
        let x = ~~10
        return x >= 5
    }
    """
    let zeroArgPrefixCandidates = try Scanner.scan(file: "Sources/Demo/Prefix.swift", source: zeroArgCustomPrefix, full: false)
    let zeroArgPrefixBoundary = try #require(zeroArgPrefixCandidates.first { $0.rule == "comparison-boundary" })
    #expect(zeroArgPrefixBoundary.schema?.integerParameter == "x")
    #expect(zeroArgPrefixBoundary.schema?.threshold == "5")

    // 5. Parameterized function with local `let` still attaches integer operand observation.
    let paramLocal = """
    func paramCheck(_ a: Int) -> Bool {
        let x = a
        return x >= 5
    }
    """
    let paramCandidates = try Scanner.scan(file: "Sources/Demo/Param.swift", source: paramLocal, full: false)
    let paramBoundary = try #require(paramCandidates.first { $0.rule == "comparison-boundary" })
    #expect(paramBoundary.schema?.integerParameter == "x")
    #expect(paramBoundary.schema?.threshold == "5")
}

private func v095LocateBuiltCLIBinary() -> URL? {
    let fm = FileManager.default
    let testBinDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    var candidates: [URL] = [
        testBinDir.appendingPathComponent("targeted-mutation-swift"),
        testBinDir.deletingLastPathComponent().appendingPathComponent("targeted-mutation-swift")
    ]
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

@Test func cliAcceptsRepeatableFilterAndHandlesClosedPipeWithoutSigpipeCrash() throws {
    let bin = try #require(v095LocateBuiltCLIBinary(), "Built targeted-mutation-swift CLI binary must exist")

    // 1. Repeatable --filter / --test and --skip-filter are accepted (not rejected as duplicates).
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-cli-filter-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try "// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: \"Demo\")\n"
        .write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try "func f(_ x: Int) -> Bool { x >= 1 }\n".write(to: root.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: root) }
    let multi = try ProcessRunner().run(bin.path, ["list", root.path, "--filter", "A", "--test", "B", "--skip-filter", "C"], at: root, timeout: 15)
    #expect(multi.code == 0, "Unexpected CLI failure: \(multi.output)")
    #expect(!multi.output.contains("may only be specified once"))

    // 2. Writing to closed stdout AND closed stderr returns exit 1 (neither SIGPIPE 141 nor NSException crash).
    let pyScript = """
    import os, subprocess, sys
    r1, w1 = os.pipe()
    os.close(r1)
    r2, w2 = os.pipe()
    os.close(r2)
    p = subprocess.Popen([sys.argv[1], "--help"], stdout=w1, stderr=w2)
    os.close(w1)
    os.close(w2)
    p.wait(timeout=10)
    print(f"RC={p.returncode}")
    """
    let pipeRes = try ProcessRunner().run("/usr/bin/python3", ["-c", pyScript, bin.path], at: FileManager.default.temporaryDirectory, timeout: 15)
    #expect(pipeRes.success)
    #expect(pipeRes.output.contains("RC=1"), "Expected exit 1 on closed pipes, got: \(pipeRes.output)")
}
