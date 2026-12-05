import Foundation
import Testing
@testable import TMTCore

private func etaScopeSwiftDriver() -> String {
    if let env = ProcessInfo.processInfo.environment["TMT_SWIFT_DRIVER"], !env.isEmpty {
        return env
    }
    #if os(macOS)
    return "/usr/bin/swift"
    #else
    return "swift"
    #endif
}

private func etaScopeCreateTempPackage(sources: [String: String], tests: [String: String] = [:]) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-eta-scope-\(UUID().uuidString)", isDirectory: true)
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
            func testAlpha() {
                XCTAssertTrue(alpha(5))
                XCTAssertFalse(alpha(4))
            }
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

private func etaScopeRun(_ executable: String, _ args: [String], at dir: URL) throws -> CommandResult {
    try ProcessRunner().run(executable, args, at: dir, timeout: 30)
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ line: String) {
        lock.lock()
        storage.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@Test func initialETAPICTMatrixCoversCalculationAndFormatting() throws {
    struct Row {
        let route: String
        let progressEnabled: Bool
        let timing: String
        let parallelism: Int
        let candidates: Int
        let expectedLine: String?
    }
    // Generated from docs.local/coverage-ledger/initial-eta.tsv (12 rows, 7 seeds) with independent hardcoded expectations
    let rows: [Row] = [
        Row(route: "shared", progressEnabled: true, timing: "seconds", parallelism: 1, candidates: 8,
            expectedLine: "Evaluating 8 shared candidates (estimated ~24s from baseline, 1 worker)"),
        Row(route: "source", progressEnabled: true, timing: "seconds", parallelism: 4, candidates: 8,
            expectedLine: "Evaluating 8 source candidates (estimated ~6s from baseline, 4 workers)"),
        Row(route: "source", progressEnabled: true, timing: "minutes", parallelism: 4, candidates: 8,
            expectedLine: "Evaluating 8 source candidates (estimated ~1m30s from baseline, 4 workers)"),
        Row(route: "source", progressEnabled: true, timing: "subsecond", parallelism: 1, candidates: 1,
            expectedLine: "Evaluating 1 source candidate (estimated ~<1s from baseline, 1 worker)"),
        Row(route: "source", progressEnabled: true, timing: "zero", parallelism: 1, candidates: 8,
            expectedLine: "Evaluating 8 source candidates"),
        Row(route: "source", progressEnabled: false, timing: "seconds", parallelism: 4, candidates: 8, expectedLine: nil),
        Row(route: "shared", progressEnabled: false, timing: "seconds", parallelism: 1, candidates: 8, expectedLine: nil),
        Row(route: "shared", progressEnabled: false, timing: "minutes", parallelism: 4, candidates: 1, expectedLine: nil),
        Row(route: "shared", progressEnabled: true, timing: "seconds", parallelism: 1, candidates: 1,
            expectedLine: "Evaluating 1 shared candidate (estimated ~3s from baseline, 1 worker)"),
        Row(route: "shared", progressEnabled: false, timing: "zero", parallelism: 4, candidates: 1, expectedLine: nil),
        Row(route: "source", progressEnabled: true, timing: "minutes", parallelism: 1, candidates: 8,
            expectedLine: "Evaluating 8 source candidates (estimated ~6m0s from baseline, 1 worker)"),
        Row(route: "shared", progressEnabled: false, timing: "subsecond", parallelism: 4, candidates: 8, expectedLine: nil),
    ]

    for row in rows {
        let perCandidate: Double
        switch row.timing {
        case "zero": perCandidate = 0
        case "subsecond": perCandidate = 0.25
        case "seconds": perCandidate = 3.0
        case "minutes": perCandidate = 45.0
        default: fatalError("unexpected timing")
        }

        let box = LockedLines()
        let sink: (@Sendable (String) -> Void)? = row.progressEnabled ? { @Sendable line in box.append(line) } : nil
        let telemetry = Telemetry(sink)
        telemetry.beginEvaluation(
            mode: row.route,
            candidates: row.candidates,
            perCandidateSeconds: perCandidate,
            parallelism: row.parallelism
        )

        if let expectedLine = row.expectedLine {
            #expect(box.lines == [expectedLine])
        } else {
            #expect(box.lines.isEmpty, "Disabled progress sink must not emit lines")
        }
    }

    // Hardcoded formatting boundary checks
    #expect(Telemetry.formatInitialETA(0.1) == "<1s")
    #expect(Telemetry.formatInitialETA(59.0) == "59s")
    #expect(Telemetry.formatInitialETA(60.0) == "1m0s")
    #expect(Telemetry.formatInitialETA(3600.0) == "1h0m")

    // Invalid / non-finite edge cases return nil
    #expect(Telemetry.estimateDuration(candidates: 0, perCandidateSeconds: 2.0, parallelism: 4) == nil)
    #expect(Telemetry.estimateDuration(candidates: 4, perCandidateSeconds: -1.0, parallelism: 4) == nil)
    #expect(Telemetry.estimateDuration(candidates: 4, perCandidateSeconds: .nan, parallelism: 4) == nil)
    #expect(Telemetry.estimateDuration(candidates: 4, perCandidateSeconds: .infinity, parallelism: 4) == nil)
}

@Test func unmatchedScopePICTMatrixEnforcesImmediateIncludeAndLinesErrors() throws {
    let dir = try etaScopeCreateTempPackage(sources: [
        "Sources/Demo/Alpha.swift": "public func alpha(_ x: Int) -> Bool {\n    return x >= 5\n}\n",
        "Sources/Demo/Beta.swift": "public func beta(_ x: Int) -> Bool {\n    return x < 10\n}\n",
    ])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(try etaScopeRun("git", ["init", "-q"], at: dir).success)
    #expect(try etaScopeRun("git", ["config", "user.email", "test@example.com"], at: dir).success)
    #expect(try etaScopeRun("git", ["config", "user.name", "Tester"], at: dir).success)
    #expect(try etaScopeRun("git", ["config", "commit.gpgsign", "false"], at: dir).success)
    #expect(try etaScopeRun("git", ["add", "."], at: dir).success)
    #expect(try etaScopeRun("git", ["commit", "-q", "-m", "base"], at: dir).success)
    let baseRev = try etaScopeRun("git", ["rev-parse", "HEAD"], at: dir).output.trimmingCharacters(in: .whitespacesAndNewlines)

    // Modify Alpha.swift and commit so HEAD has empty diff and baseRev has a diff on Alpha.swift:2
    try "public func alpha(_ x: Int) -> Bool {\n    return x >= 6\n}\n"
        .write(to: dir.appendingPathComponent("Sources/Demo/Alpha.swift"), atomically: true, encoding: .utf8)
    #expect(try etaScopeRun("git", ["add", "."], at: dir).success)
    #expect(try etaScopeRun("git", ["commit", "-q", "-m", "change-alpha"], at: dir).success)

    struct Row {
        let command: String
        let includeState: String
        let linesState: String
        let sinceState: String
        let failOnEmpty: Bool
    }
    // Generated from docs.local/coverage-ledger/unmatched-scope.tsv (26 rows, 11 seeds)
    let rows: [Row] = [
        Row(command: "analyze", includeState: "all_miss", linesState: "none", sinceState: "none", failOnEmpty: false),
        Row(command: "list", includeState: "all_miss", linesState: "none", sinceState: "none", failOnEmpty: false),
        Row(command: "analyze", includeState: "all_miss", linesState: "none", sinceState: "empty_diff", failOnEmpty: false),
        Row(command: "analyze", includeState: "all_miss", linesState: "none", sinceState: "none", failOnEmpty: true),
        Row(command: "analyze", includeState: "partial_miss", linesState: "none", sinceState: "none", failOnEmpty: false),
        Row(command: "analyze", includeState: "matched_then_excluded", linesState: "none", sinceState: "none", failOnEmpty: false),
        Row(command: "analyze", includeState: "matched_then_excluded", linesState: "none", sinceState: "none", failOnEmpty: true),
        Row(command: "analyze", includeState: "all_match", linesState: "none", sinceState: "empty_diff", failOnEmpty: false),
        Row(command: "analyze", includeState: "none", linesState: "missing_file", sinceState: "none", failOnEmpty: false),
        Row(command: "analyze", includeState: "none", linesState: "out_of_scope", sinceState: "none", failOnEmpty: false),
        Row(command: "analyze", includeState: "all_match", linesState: "valid", sinceState: "has_diff", failOnEmpty: false),
        Row(command: "list", includeState: "partial_miss", linesState: "valid", sinceState: "empty_diff", failOnEmpty: true),
        Row(command: "list", includeState: "none", linesState: "valid", sinceState: "has_diff", failOnEmpty: true),
        Row(command: "list", includeState: "all_match", linesState: "out_of_scope", sinceState: "empty_diff", failOnEmpty: true),
        Row(command: "list", includeState: "matched_then_excluded", linesState: "missing_file", sinceState: "has_diff", failOnEmpty: true),
        Row(command: "list", includeState: "matched_then_excluded", linesState: "valid", sinceState: "empty_diff", failOnEmpty: true),
        Row(command: "list", includeState: "all_match", linesState: "missing_file", sinceState: "empty_diff", failOnEmpty: false),
        Row(command: "analyze", includeState: "all_miss", linesState: "valid", sinceState: "has_diff", failOnEmpty: false),
        Row(command: "list", includeState: "partial_miss", linesState: "missing_file", sinceState: "has_diff", failOnEmpty: true),
        Row(command: "analyze", includeState: "partial_miss", linesState: "out_of_scope", sinceState: "has_diff", failOnEmpty: true),
        Row(command: "list", includeState: "none", linesState: "none", sinceState: "has_diff", failOnEmpty: true),
        Row(command: "analyze", includeState: "matched_then_excluded", linesState: "out_of_scope", sinceState: "none", failOnEmpty: true),
        Row(command: "list", includeState: "none", linesState: "out_of_scope", sinceState: "empty_diff", failOnEmpty: false),
        Row(command: "list", includeState: "all_miss", linesState: "missing_file", sinceState: "has_diff", failOnEmpty: false),
        Row(command: "analyze", includeState: "all_match", linesState: "valid", sinceState: "none", failOnEmpty: false),
        Row(command: "list", includeState: "all_miss", linesState: "out_of_scope", sinceState: "none", failOnEmpty: true),
    ]

    let swift = etaScopeSwiftDriver()
    for (idx, row) in rows.enumerated() {
        var config = Configuration(project: dir, swift: swift)
        config.failOnEmpty = row.failOnEmpty
        switch row.includeState {
        case "none": break
        case "all_match":
            config.includes = ["Sources/Demo/Alpha.swift"]
        case "partial_miss":
            config.includes = ["Sources/Demo/Alpha.swift", "Sources/Demo/Typo.swift"]
        case "all_miss":
            config.includes = ["Sources/Demo/DoesNotExist.swift"]
        case "matched_then_excluded":
            config.includes = ["Sources/Demo/Alpha.swift"]
            config.excludes = ["Sources/Demo/Alpha.swift"]
        default: fatalError("unexpected includeState")
        }
        switch row.linesState {
        case "none": break
        case "valid":
            config.lines = [try SourceLines("Sources/Demo/Alpha.swift:2")]
        case "missing_file":
            config.lines = [try SourceLines("Sources/Demo/NoSuchFile.swift:1")]
        case "out_of_scope":
            config.lines = [try SourceLines("Tests/DemoTests/DemoTests.swift:1")]
        default: fatalError("unexpected linesState")
        }
        switch row.sinceState {
        case "none": break
        case "empty_diff":
            config.since = "HEAD"
        case "has_diff":
            config.since = baseRev
        default: fatalError("unexpected sinceState")
        }

        let isLinesError = row.linesState == "missing_file" || row.linesState == "out_of_scope" ||
            (row.linesState == "valid" && (row.includeState == "all_miss" || row.includeState == "matched_then_excluded"))
        let isUnmatchedIncludeError = row.includeState == "all_miss"
        let isEmptyScope = row.includeState == "matched_then_excluded" || row.sinceState == "empty_diff"
        let shouldThrow = isLinesError || isUnmatchedIncludeError || (isEmptyScope && row.failOnEmpty)

        if shouldThrow {
            do {
                if row.command == "list" {
                    _ = try Campaign.previewDetails(config)
                } else {
                    _ = try Campaign.run(config)
                }
                Issue.record("Row \(idx) (\(row)) expected TMTError")
            } catch let error as TMTError {
                if row.linesState == "missing_file" {
                    #expect(error.description.contains("Unknown Swift source in --lines"), "Unexpected error for row \(idx): \(error.description)")
                } else if row.includeState == "all_miss" {
                    #expect(error.description.contains("--include matched no Swift source files"), "Unexpected error for row \(idx): \(error.description)")
                } else if row.linesState == "out_of_scope" || (row.linesState == "valid" && row.includeState == "matched_then_excluded") {
                    #expect(error.description.contains("outside discovered mutation scope"), "Unexpected error for row \(idx): \(error.description)")
                } else {
                    #expect(error.description.contains("No mutation candidates selected"), "Unexpected error for row \(idx): \(error.description)")
                }
            }
        } else if isEmptyScope {
            // Legitimate empty scope (e.g. --since empty diff or --exclude) exits cleanly when failOnEmpty == false
            if row.command == "list" {
                let preview = try Campaign.previewDetails(config)
                #expect(preview.candidates.isEmpty)
            } else {
                let report = try Campaign.run(config)
                #expect(report.candidates == 0)
                #expect(report.exitCode == 0)
            }
        } else {
            // Non-empty valid scope (avoid full build/test for every matrix row by checking previewDetails)
            let preview = try Campaign.previewDetails(config)
            #expect(!preview.candidates.isEmpty, "Row \(idx) expected candidates")
            if row.includeState == "partial_miss" {
                #expect(preview.warnings.contains { $0.contains("--include pattern 'Sources/Demo/Typo.swift' matched no source files") })
            }
        }
    }

    // Empty replay with unmatched --include must also fail immediately
    var emptyReplayUnmatched = Configuration(project: dir, swift: swift)
    emptyReplayUnmatched.replayIDs = []
    emptyReplayUnmatched.includes = ["Sources/Demo/DoesNotExist.swift"]
    do {
        _ = try Campaign.previewDetails(emptyReplayUnmatched)
        Issue.record("Expected error for empty replay with unmatched --include")
    } catch let error as TMTError {
        #expect(error.description.contains("--include matched no Swift source files"))
    }

    // Matched-then-excluded --include combined with an unmatched typo --include must still warn on the typo in both list and analyze (including empty replay)
    var mixedExcludedAndTypo = Configuration(project: dir, swift: swift)
    mixedExcludedAndTypo.includes = ["Sources/Demo/Alpha.swift", "Sources/Demo/Typo.swift"]
    mixedExcludedAndTypo.excludes = ["Sources/Demo/Alpha.swift"]
    let mixedPreview = try Campaign.previewDetails(mixedExcludedAndTypo)
    #expect(mixedPreview.candidates.isEmpty)
    #expect(mixedPreview.warnings.contains { $0.contains("--include pattern 'Sources/Demo/Typo.swift' matched no source files") })
    let mixedReport = try Campaign.run(mixedExcludedAndTypo)
    #expect(mixedReport.candidates == 0)
    #expect(mixedReport.stats.warnings?.contains { $0.contains("--include pattern 'Sources/Demo/Typo.swift' matched no source files") } == true)

    var emptyReplayMixed = mixedExcludedAndTypo
    emptyReplayMixed.replayIDs = []
    let emptyReplayMixedPreview = try Campaign.previewDetails(emptyReplayMixed)
    #expect(emptyReplayMixedPreview.candidates.isEmpty)
    #expect(emptyReplayMixedPreview.emptyScopeReason == "previous report contained 0 surviving gaps to replay")
    #expect(emptyReplayMixedPreview.warnings == ["--include pattern 'Sources/Demo/Typo.swift' matched no source files."])
    let emptyReplayMixedReport = try Campaign.run(emptyReplayMixed)
    #expect(emptyReplayMixedReport.candidates == 0)
    #expect(emptyReplayMixedReport.stats.emptyScopeReason == "previous report contained 0 surviving gaps to replay")
    #expect(emptyReplayMixedReport.stats.warnings == ["--include pattern 'Sources/Demo/Typo.swift' matched no source files."])
}

@Test func campaignEmitsInitialETAOnSharedAndSourceOnlyRoutes() throws {
    let dir = try etaScopeCreateTempPackage(sources: [
        "Sources/Demo/Alpha.swift": "public func alpha(_ x: Int) -> Bool {\n    return x >= 5\n}\n",
    ])
    defer { try? FileManager.default.removeItem(at: dir) }

    let swift = etaScopeSwiftDriver()

    // 1. Shared route with progress enabled emits initial ETA at evaluation start
    var sharedConfig = Configuration(project: dir, swift: swift)
    sharedConfig.rules = ["comparison-boundary"]
    let sharedLines = LockedLines()
    let sharedReport = try Campaign.run(sharedConfig) { sharedLines.append($0) }
    #expect(sharedReport.candidates > 0)
    #expect(sharedLines.lines.contains { $0.contains("Evaluating ") && $0.contains("shared candidate") && $0.contains("estimated ~") && $0.contains("1 worker") })

    // 2. Source-only route with progress enabled emits initial ETA at evaluation start
    var sourceConfig = Configuration(project: dir, swift: swift)
    sourceConfig.sourceOnly = true
    sourceConfig.rules = ["comparison-boundary"]
    let sourceLines = LockedLines()
    let sourceReport = try Campaign.run(sourceConfig) { sourceLines.append($0) }
    #expect(sourceReport.candidates > 0)
    #expect(sourceLines.lines.contains { $0.contains("Evaluating ") && $0.contains("source candidate") && $0.contains("estimated ~") })
}
