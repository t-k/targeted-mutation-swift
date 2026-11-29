import Foundation
import Testing
@testable import TMTCore

@Test func sharedControlTimeoutIncludesElapsedLimitAndFlagHint() {
    let timedOut = TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "lastTest=AppTests.SlowTests/testSlow")
    let message = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: timedOut,
        expectedInventory: ["xctest:-[AppTests.SlowTests testSlow]"],
        writeError: false,
        elapsedSeconds: 120.4,
        timeoutSeconds: 120
    )
    #expect(message.contains("Shared control run timed out"))
    #expect(message.contains("limit 120s"))
    #expect(message.contains("--timeout <SECONDS>"))
    #expect(message.contains("lastTest=AppTests.SlowTests/testSlow"))

    let mismatch = TestResult(state: .passed, inventory: ["swift-testing:a()", "swift-testing:extra()"], failedTests: [], detail: "")
    let diffMessage = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: mismatch,
        expectedInventory: ["swift-testing:a()", "swift-testing:missing()"],
        writeError: false,
        elapsedSeconds: 2.0,
        timeoutSeconds: 30
    )
    #expect(diffMessage.contains("expected 2, got 2"))
    #expect(diffMessage.contains("missing: swift-testing:missing()"))
    #expect(diffMessage.contains("extra: swift-testing:extra()"))
}

@Test func projectConfigParsesBackendSectionsInTOMLAndJSON() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v080-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let tomlURL = tmp.appendingPathComponent("tmt.toml")
    try """
    full = true
    jobs = 4
    audit_ignores = true

    [swiftpm]
    swift_build_system = "native"
    timeout = 30

    [xcode]
    scheme = "DemoApp"
    destination = "platform=iOS Simulator,name=iPhone 17"
    timeout = 300
    after_failed_trial = "scripts/reset-e2e.sh"
    """.write(to: tomlURL, atomically: true, encoding: .utf8)

    let tomlCfg = try ProjectConfig.load(from: tomlURL)
    let swiftpmResolved = tomlCfg.resolved(forXcode: false)
    #expect(swiftpmResolved.full == true)
    #expect(swiftpmResolved.jobs == 4)
    #expect(swiftpmResolved.auditIgnores == true)
    #expect(swiftpmResolved.swiftBuildSystem == "native")
    #expect(swiftpmResolved.timeout == 30)
    #expect(swiftpmResolved.scheme == nil)
    #expect(swiftpmResolved.afterFailedTrial == nil)

    let xcodeResolved = tomlCfg.resolved(forXcode: true)
    #expect(xcodeResolved.full == true)
    #expect(xcodeResolved.scheme == "DemoApp")
    #expect(xcodeResolved.destination == "platform=iOS Simulator,name=iPhone 17")
    #expect(xcodeResolved.timeout == 300)
    #expect(xcodeResolved.afterFailedTrial == "scripts/reset-e2e.sh")
    #expect(xcodeResolved.swiftBuildSystem == nil)

    let jsonURL = tmp.appendingPathComponent("tmt.json")
    try """
    {
      "full": true,
      "swiftpm": { "swift_build_system": "swiftbuild", "timeout": 45 },
      "xcode": { "scheme": "App", "timeout": 240, "after_failed_trial": "scripts/reset.sh" }
    }
    """.write(to: jsonURL, atomically: true, encoding: .utf8)

    let jsonCfg = try ProjectConfig.load(from: jsonURL)
    #expect(jsonCfg.resolved(forXcode: false).swiftBuildSystem == "swiftbuild")
    #expect(jsonCfg.resolved(forXcode: false).timeout == 45)
    #expect(jsonCfg.resolved(forXcode: true).scheme == "App")
    #expect(jsonCfg.resolved(forXcode: true).timeout == 240)
    #expect(jsonCfg.resolved(forXcode: true).afterFailedTrial == "scripts/reset.sh")

    // Unknown section rejected
    let badSection = tmp.appendingPathComponent("bad-section.toml")
    try """
    [unknown]
    full = true
    """.write(to: badSection, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badSection) }

    // Duplicate section rejected
    let dupSection = tmp.appendingPathComponent("dup-section.toml")
    try """
    [xcode]
    scheme = "A"
    [xcode]
    timeout = 10
    """.write(to: dupSection, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: dupSection) }

    // Control char in after_failed_trial rejected
    let badHook = tmp.appendingPathComponent("bad-hook.json")
    try "{\"after_failed_trial\": \"echo bad\\u0007\"}".write(to: badHook, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badHook) }

    // Cross-backend keys inside the wrong section are rejected
    let badSwiftpmKey = tmp.appendingPathComponent("bad-swiftpm.toml")
    try """
    [swiftpm]
    xcode = "App.xcodeproj"
    """.write(to: badSwiftpmKey, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badSwiftpmKey) }

    let badXcodeKey = tmp.appendingPathComponent("bad-xcode.toml")
    try """
    [xcode]
    swift_build_system = "native"
    """.write(to: badXcodeKey, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badXcodeKey) }
}

@Test func cliAppliesBackendSectionAndHandlesConfigConflictsGracefully() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v080-cli-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        products: [.library(name: "Demo", targets: ["Demo"])],
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"])
        ]
    )
    """.write(to: tmp.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try """
    public func check(_ x: Int) -> Bool {
        return x >= 10
    }
    """.write(to: tmp.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    // Locate built targeted-mutation-swift binary in build directory
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let cliBinary = packageRoot.appendingPathComponent(".build/debug/targeted-mutation-swift")
    guard FileManager.default.isExecutableFile(atPath: cliBinary.path) else {
        Issue.record("CLI binary not found at \(cliBinary.path)")
        return
    }

    // 1. Config with [swiftpm] and [xcode] sections + top-level source_only = true + top-level scheme
    try """
    source_only = true
    scheme = "UnusedInSwiftPM"

    [swiftpm]
    full = false

    [xcode]
    scheme = "App"
    destination = "platform=iOS Simulator,name=iPhone 17"
    """.write(to: tmp.appendingPathComponent("tmt.toml"), atomically: true, encoding: .utf8)

    let runner = ProcessRunner()

    // SwiftPM list with --audit should warn and ignore config source_only & scheme rather than erroring
    let okRes = try runner.run(cliBinary.path, ["list", tmp.path, "--audit"], at: tmp, timeout: 30)
    #expect(okRes.success, "Expected CLI list to succeed, output: \(okRes.output)")
    #expect(okRes.output.contains("Ignoring config key 'source_only'"))
    #expect(okRes.output.contains("Ignoring config key 'scheme'"))

    // Explicit conflicting CLI flags (--source-only --audit) still fail with exit 1
    let conflictRes = try runner.run(cliBinary.path, ["list", tmp.path, "--no-config", "--source-only", "--audit"], at: tmp, timeout: 30)
    #expect(!conflictRes.success)
    #expect(conflictRes.output.contains("--audit requires the shared execution route"))

    // Explicit CLI --scheme without --xcode still fails
    let schemeErr = try runner.run(cliBinary.path, ["list", tmp.path, "--no-config", "--scheme", "App"], at: tmp, timeout: 30)
    #expect(!schemeErr.success)
    #expect(schemeErr.output.contains("--scheme and --destination require --xcode"))
}

@Test func afterFailedTrialHookRunsOnNonPassAndRecordsWarnings() throws {
    struct Row {
        let outcome: String
        let abnormalHook: String
        let failedHook: String
        let auditIgnores: String
    }
    // All 22 rows from docs.local/coverage-ledger/dogfood-v080-hooks-ignores.tsv
    let rows: [Row] = [
        Row(outcome: "passed", abnormalHook: "ok", failedHook: "ok", auditIgnores: "off"),
        Row(outcome: "failed", abnormalHook: "ok", failedHook: "ok", auditIgnores: "off"),
        Row(outcome: "timeout", abnormalHook: "ok", failedHook: "ok", auditIgnores: "off"),
        Row(outcome: "crashed", abnormalHook: "ok", failedHook: "ok", auditIgnores: "off"),
        Row(outcome: "signal", abnormalHook: "ok", failedHook: "ok", auditIgnores: "off"),
        Row(outcome: "unconfirmed", abnormalHook: "ok", failedHook: "ok", auditIgnores: "off"),
        Row(outcome: "failed", abnormalHook: "none", failedHook: "fail", auditIgnores: "on_killed"),
        Row(outcome: "passed", abnormalHook: "none", failedHook: "none", auditIgnores: "on_survivor"),
        Row(outcome: "crashed", abnormalHook: "fail", failedHook: "none", auditIgnores: "on_killed"),
        Row(outcome: "timeout", abnormalHook: "ok", failedHook: "fail", auditIgnores: "on_killed"),
        Row(outcome: "unconfirmed", abnormalHook: "fail", failedHook: "fail", auditIgnores: "on_survivor"),
        Row(outcome: "passed", abnormalHook: "fail", failedHook: "fail", auditIgnores: "off"),
        Row(outcome: "timeout", abnormalHook: "fail", failedHook: "ok", auditIgnores: "on_survivor"),
        Row(outcome: "crashed", abnormalHook: "none", failedHook: "none", auditIgnores: "off"),
        Row(outcome: "passed", abnormalHook: "none", failedHook: "ok", auditIgnores: "on_killed"),
        Row(outcome: "timeout", abnormalHook: "ok", failedHook: "none", auditIgnores: "on_survivor"),
        Row(outcome: "crashed", abnormalHook: "ok", failedHook: "fail", auditIgnores: "on_survivor"),
        Row(outcome: "timeout", abnormalHook: "none", failedHook: "none", auditIgnores: "on_survivor"),
        Row(outcome: "failed", abnormalHook: "fail", failedHook: "none", auditIgnores: "on_survivor"),
        Row(outcome: "signal", abnormalHook: "fail", failedHook: "fail", auditIgnores: "on_survivor"),
        Row(outcome: "signal", abnormalHook: "none", failedHook: "none", auditIgnores: "on_killed"),
        Row(outcome: "unconfirmed", abnormalHook: "none", failedHook: "none", auditIgnores: "on_killed"),
    ]

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v080-hooks-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    for (idx, row) in rows.enumerated() {
        let abnormalMarker = tmp.appendingPathComponent("abn-\(idx).txt")
        let failedMarker = tmp.appendingPathComponent("fail-\(idx).txt")
        let cmd: CommandResult
        let parsed: TestResult
        let expectAbnormal: Bool
        let expectFailed: Bool
        let expectedOutcome: String?
        switch row.outcome {
        case "passed":
            cmd = CommandResult(code: 0, signal: 0, timedOut: false, output: "")
            parsed = TestResult(state: .passed, inventory: ["swift-testing:t()"], failedTests: [], detail: "")
            expectAbnormal = false
            expectFailed = false
            expectedOutcome = nil
        case "failed":
            cmd = CommandResult(code: 1, signal: 0, timedOut: false, output: "")
            parsed = TestResult(state: .failed, inventory: ["swift-testing:t()"], failedTests: ["swift-testing:t()"], detail: "")
            expectAbnormal = false
            expectFailed = true
            expectedOutcome = "failed"
        case "timeout":
            cmd = CommandResult(code: 0, signal: 0, timedOut: true, output: "")
            parsed = TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "")
            expectAbnormal = true
            expectFailed = true
            expectedOutcome = "timeout"
        case "crashed":
            cmd = CommandResult(code: 0, signal: 6, timedOut: false, output: "Fatal error: crash")
            parsed = TestResult(state: .crashed, inventory: [], failedTests: ["runtime-trap"], detail: "")
            expectAbnormal = true
            expectFailed = true
            expectedOutcome = "signal-6"
        case "signal":
            cmd = CommandResult(code: 0, signal: 9, timedOut: false, output: "")
            parsed = TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: "")
            expectAbnormal = true
            expectFailed = true
            expectedOutcome = "signal-9"
        case "unconfirmed":
            cmd = CommandResult(code: 1, signal: 0, timedOut: false, output: "")
            parsed = TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: "")
            expectAbnormal = false
            expectFailed = true
            expectedOutcome = "unconfirmed"
        default:
            fatalError("unexpected outcome")
        }

        let abnormal: AbnormalExitHookRunner? = switch row.abnormalHook {
        case "none": nil
        case "ok": AbnormalExitHookRunner(command: "printf '%s' \"$TMT_ABNORMAL_EXIT_REASON\" > '\(abnormalMarker.path)'", timeout: 5)
        case "fail": AbnormalExitHookRunner(command: "echo abn-fail >&2; exit 2", timeout: 5)
        default: fatalError()
        }
        let failed: FailedTrialHookRunner? = switch row.failedHook {
        case "none": nil
        case "ok": FailedTrialHookRunner(command: "printf '%s' \"$TMT_TRIAL_OUTCOME\" > '\(failedMarker.path)'", timeout: 5)
        case "fail": FailedTrialHookRunner(command: "echo trial-fail >&2; exit 3", timeout: 5)
        default: fatalError()
        }

        abnormal?.runIfAbnormal(command: cmd, parsed: parsed, at: tmp)
        failed?.runIfFailed(command: cmd, parsed: parsed, at: tmp)

        if let abnormal {
            #expect(abnormal.runs == (expectAbnormal ? 1 : 0))
            if expectAbnormal && row.abnormalHook == "fail" {
                #expect(abnormal.warnings.count == 1)
            } else {
                #expect(abnormal.warnings.isEmpty)
            }
        }
        if let failed {
            #expect(failed.runs == (expectFailed ? 1 : 0))
            if expectFailed {
                if row.failedHook == "ok" {
                    let recorded = try String(contentsOf: failedMarker, encoding: .utf8)
                    #expect(recorded == expectedOutcome)
                    #expect(failed.warnings.isEmpty)
                } else {
                    #expect(failed.warnings.count == 1)
                    #expect(failed.warnings[0].contains("after_failed_trial hook failed"))
                }
            } else {
                #expect(!FileManager.default.fileExists(atPath: failedMarker.path))
                #expect(failed.warnings.isEmpty)
            }
        }
    }
}

@Test func auditIgnoresWarnsWhenDirectiveHidesKillableMutations() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v080-audit-ignore-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        products: [.library(name: "Demo", targets: ["Demo"])],
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"])
        ]
    )
    """.write(to: tmp.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func isAdult(_ age: Int) -> Bool {
        return age >= 18 // tmt:ignore broad ignore
    }
    """.write(to: tmp.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    try """
    import Testing
    @testable import Demo
    @Test func adultCheck() {
        #expect(isAdult(17) == false)
        #expect(isAdult(18) == true)
    }
    """.write(to: tmp.appendingPathComponent("Tests/DemoTests/DemoTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swift = "/usr/bin/swift"
    #else
    let swift = "swift"
    #endif

    // Default (auditIgnores = false): suppressed with zero builds and no killable-ignore warning
    let normalCfg = Configuration(project: tmp, swift: swift)
    let normalReport = try Campaign.run(normalCfg)
    #expect(normalReport.exitCode == 0)
    #expect(normalReport.findings.allSatisfy { $0.status == .suppressed })
    #expect(normalReport.stats.builds == 0)
    #expect(!(normalReport.stats.warnings?.contains(where: { $0.contains("also matched") }) ?? false))

    // With auditIgnores = true: evaluates ignored mutations, keeps them suppressed, emits warning
    var auditCfg = Configuration(project: tmp, swift: swift)
    auditCfg.auditIgnores = true
    let auditReport = try Campaign.run(auditCfg)
    #expect(auditReport.exitCode == 0)
    #expect(auditReport.findings.allSatisfy { $0.status == .suppressed })
    #expect(auditReport.stats.builds > 0)
    let warnings = try #require(auditReport.stats.warnings)
    #expect(warnings.contains(where: { $0.contains("tmt:ignore at Sources/Demo/Demo.swift:2 also matched") && $0.contains("killed mutation(s)") }))
}

@Test func inlineBlockCommentIgnoreSuppressesMutation() throws {
    let source = """
    func label(_ flag: Bool) -> String {
        return flag
            ? /* tmt:ignore[string-empty] UI copy */ "Active"
            : "Inactive"
    }
    """
    let scanned = try Scanner.scanWithDiagnostics(file: "Sources/UI.swift", source: source, full: true)
    let active = try #require(scanned.candidates.first(where: { $0.rule == "string-empty" && $0.before == "\"Active\"" }))
    let inactive = try #require(scanned.candidates.first(where: { $0.rule == "string-empty" && $0.before == "\"Inactive\"" }))
    #expect(active.suppression == "UI copy")
    #expect(active.suppressionLine == 3)
    #expect(inactive.suppression == nil)
    #expect(scanned.warnings.isEmpty)
}

@Test func runStatsDecodesLegacyAndEncodesAfterFailedTrialRuns() throws {
    var stats = RunStats()
    stats.afterFailedTrialRuns = 3
    let report = Report(findings: [], stats: stats, elapsedSeconds: 0.2)
    let jsonData = try Reporting.report(report, as: .json)
    let decoded = try JSONDecoder().decode(Report.self, from: jsonData)
    #expect(decoded.stats.afterFailedTrialRuns == 3)

    let textData = try Reporting.report(report, as: .text)
    let text = String(decoding: textData, as: UTF8.self)
    #expect(text.contains("After-failed-trial hook runs 3"))

    let legacyJSON = """
    {
      "schema": 1,
      "candidates": 0,
      "counts": {},
      "stats": {
        "builds": 1,
        "mutationReplays": 0,
        "directReplays": 0,
        "sourceRuns": 0,
        "resumed": 0
      },
      "findings": [],
      "elapsedSeconds": 0.1
    }
    """
    let legacy = try JSONDecoder().decode(Report.self, from: Data(legacyJSON.utf8))
    #expect(legacy.stats.afterFailedTrialRuns == nil)
}

@Test func auditIgnoresPreservesIncompleteAndReportOnlyReconstructsWarningsAndHookChangesFingerprint() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v080-audit-ckpt-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        products: [.library(name: "Demo", targets: ["Demo"])],
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"])
        ]
    )
    """.write(to: tmp.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func isAdult(_ age: Int) -> Bool {
        return age >= 18 // tmt:ignore broad ignore
    }
    """.write(to: tmp.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    try """
    import Testing
    @testable import Demo
    @Test func adultCheck() {
        #expect(isAdult(17) == false)
        #expect(isAdult(18) == true)
    }
    """.write(to: tmp.appendingPathComponent("Tests/DemoTests/DemoTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swift = "/usr/bin/swift"
    #else
    let swift = "swift"
    #endif

    // 1. Run with --audit-ignores and --checkpoint, then verify --report-only reconstructs audit warnings
    let ckpt = tmp.appendingPathComponent("audit.ckpt.jsonl")
    var auditCfg = Configuration(project: tmp, swift: swift)
    auditCfg.auditIgnores = true
    auditCfg.checkpoint = ckpt
    let initialReport = try Campaign.run(auditCfg)
    #expect(initialReport.exitCode == 0)
    #expect(initialReport.stats.warnings?.contains(where: { $0.contains("also matched") }) == true)

    var reportOnlyCfg = auditCfg
    reportOnlyCfg.reportOnly = true
    let reconstructed = try Campaign.run(reportOnlyCfg)
    #expect(reconstructed.exitCode == 0)
    #expect(reconstructed.findings.allSatisfy { $0.status == .suppressed })
    #expect(reconstructed.stats.warnings?.contains(where: { $0.contains("also matched") }) == true)

    // 2. Changing afterFailedTrial changes checkpoint fingerprint
    let ws = try Workspace(project: tmp, workspace: tmp, excludingPaths: [ckpt])
    defer { try? ws.cleanup() }
    let candidates = try Campaign.preview(auditCfg)
    let keyA = try Journal.identity(workspace: ws, configuration: auditCfg, candidates: candidates)
    var hookCfg = auditCfg
    hookCfg.afterFailedTrial = "echo reset"
    let keyB = try Journal.identity(workspace: ws, configuration: hookCfg, candidates: candidates)
    #expect(keyA != keyB)

    // 3. Incomplete status (.timeout) on an audited suppressed candidate is preserved (not masked as .suppressed)
    let firstCandidate = try #require(candidates.first)
    let timeoutFinding = Finding(firstCandidate, .timeout, "replayed", "Timed out")
    let report = Report(findings: [timeoutFinding], stats: RunStats(), elapsedSeconds: 0.1)
    #expect(report.exitCode == 3)
}

