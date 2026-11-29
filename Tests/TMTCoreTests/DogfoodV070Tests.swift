import Foundation
import Testing
@testable import TMTCore

@Test func runStatsAlwaysEncodesKillGraceCountsAndDecodesLegacyJSON() throws {
    let report = Report(findings: [], stats: RunStats(), elapsedSeconds: 0.5)
    #expect(report.evaluation == "complete")
    #expect(report.exitCode == 0)

    let jsonData = try Reporting.report(report, as: .json)
    let jsonObj = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
    #expect(jsonObj["evaluation"] as? String == "complete")
    let statsObj = try #require(jsonObj["stats"] as? [String: Any])
    #expect(statsObj["killGraceExited"] as? Int == 0)
    #expect(statsObj["killGraceEscalations"] as? Int == 0)

    let jsonlData = try Reporting.report(report, as: .jsonl)
    let firstLine = try #require(String(decoding: jsonlData, as: UTF8.self).split(separator: "\n").first)
    let headerObj = try #require(try JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any])
    #expect(headerObj["evaluation"] as? String == "complete")
    let headerStats = try #require(headerObj["stats"] as? [String: Any])
    #expect(headerStats["killGraceExited"] as? Int == 0)
    #expect(headerStats["killGraceEscalations"] as? Int == 0)

    // Legacy JSON without evaluation, killGraceExited, killGraceEscalations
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
    let decoded = try JSONDecoder().decode(Report.self, from: Data(legacyJSON.utf8))
    #expect(decoded.evaluation == "complete")
    #expect(decoded.stats.killGraceExited == 0)
    #expect(decoded.stats.killGraceEscalations == 0)
    #expect(decoded.stats.builds == 1)
}

@Test func processRunnerReportsKillGraceExitedAndEscalatedMutuallyExclusively() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v070-grace-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let runner = ProcessRunner()
    let counter = EscalationCounter()

    let graceful = try runner.run(
        "/bin/sh", ["-c", "trap 'exit 0' TERM; sleep 10"],
        at: tmp, timeout: 0.25, killGrace: 1.5, escalations: counter
    )
    #expect(graceful.timedOut)
    #expect(graceful.exitedDuringGrace)
    #expect(!graceful.sigkillEscalated)
    #expect(counter.exitedCount == 1)
    #expect(counter.count == 0)

    let escalated = try runner.run(
        "/bin/sh", ["-c", "trap '' TERM; sleep 10"],
        at: tmp, timeout: 0.25, killGrace: 0.2, escalations: counter
    )
    #expect(escalated.timedOut)
    #expect(!escalated.exitedDuringGrace)
    #expect(escalated.sigkillEscalated)
    #expect(counter.exitedCount == 1)
    #expect(counter.count == 1)
}

@Test func afterAbnormalExitHookRunsOnlyOnAbnormalExitAndRecordsWarnings() throws {
    struct Row {
        let killGrace: String
        let testOutcome: String
        let graceResult: String
        let hookConfig: String
    }
    // All 18 rows from docs.local/coverage-ledger/dogfood-v070-process.tsv
    let rows: [Row] = [
        Row(killGrace: "zero", testOutcome: "passed", graceResult: "none", hookConfig: "none"),
        Row(killGrace: "zero", testOutcome: "failed", graceResult: "none", hookConfig: "succeeds"),
        Row(killGrace: "zero", testOutcome: "crashed", graceResult: "none", hookConfig: "succeeds"),
        Row(killGrace: "zero", testOutcome: "timed_out", graceResult: "none", hookConfig: "succeeds"),
        Row(killGrace: "zero", testOutcome: "signal", graceResult: "none", hookConfig: "fails"),
        Row(killGrace: "nonzero", testOutcome: "timed_out", graceResult: "exited", hookConfig: "succeeds"),
        Row(killGrace: "nonzero", testOutcome: "timed_out", graceResult: "escalated", hookConfig: "succeeds"),
        Row(killGrace: "nonzero", testOutcome: "timed_out", graceResult: "escalated", hookConfig: "fails"),
        Row(killGrace: "nonzero", testOutcome: "passed", graceResult: "none", hookConfig: "fails"),
        Row(killGrace: "nonzero", testOutcome: "crashed", graceResult: "none", hookConfig: "fails"),
        Row(killGrace: "nonzero", testOutcome: "signal", graceResult: "exited", hookConfig: "none"),
        Row(killGrace: "nonzero", testOutcome: "timed_out", graceResult: "escalated", hookConfig: "none"),
        Row(killGrace: "nonzero", testOutcome: "crashed", graceResult: "none", hookConfig: "none"),
        Row(killGrace: "nonzero", testOutcome: "failed", graceResult: "none", hookConfig: "fails"),
        Row(killGrace: "zero", testOutcome: "failed", graceResult: "none", hookConfig: "none"),
        Row(killGrace: "nonzero", testOutcome: "passed", graceResult: "none", hookConfig: "succeeds"),
        Row(killGrace: "nonzero", testOutcome: "signal", graceResult: "escalated", hookConfig: "succeeds"),
        Row(killGrace: "nonzero", testOutcome: "signal", graceResult: "exited", hookConfig: "fails"),
    ]

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v070-hook-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    for (idx, row) in rows.enumerated() {
        let marker = tmp.appendingPathComponent("hook-\(idx).txt")
        let cmd: CommandResult
        let parsed: TestResult
        let expectAbnormal: Bool
        switch row.testOutcome {
        case "passed":
            cmd = CommandResult(code: 0, signal: 0, timedOut: false, output: "")
            parsed = TestResult(state: .passed, inventory: ["swift-testing:t()"], failedTests: [], detail: "")
            expectAbnormal = false
        case "failed":
            cmd = CommandResult(code: 1, signal: 0, timedOut: false, output: "")
            parsed = TestResult(state: .failed, inventory: ["swift-testing:t()"], failedTests: ["swift-testing:t()"], detail: "")
            expectAbnormal = false
        case "crashed":
            cmd = CommandResult(code: 0, signal: 6, timedOut: false, output: "Fatal error: boom")
            parsed = TestResult(state: .crashed, inventory: [], failedTests: ["runtime-trap"], detail: "")
            expectAbnormal = true
        case "timed_out":
            cmd = CommandResult(
                code: 0, signal: 0, timedOut: true, output: "",
                sigkillEscalated: row.graceResult == "escalated",
                exitedDuringGrace: row.graceResult == "exited"
            )
            parsed = TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "")
            expectAbnormal = true
        case "signal":
            cmd = CommandResult(
                code: 0, signal: 9, timedOut: false, output: "",
                sigkillEscalated: row.graceResult == "escalated",
                exitedDuringGrace: row.graceResult == "exited"
            )
            parsed = TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: "")
            expectAbnormal = true
        default:
            fatalError("unexpected outcome")
        }

        let hook: AbnormalExitHookRunner?
        switch row.hookConfig {
        case "none":
            hook = nil
        case "succeeds":
            hook = AbnormalExitHookRunner(command: "printf '%s' \"$TMT_ABNORMAL_EXIT_REASON\" > '\(marker.path)'", timeout: 5)
        case "fails":
            hook = AbnormalExitHookRunner(command: "echo hook-broken >&2; exit 7", timeout: 5)
        default:
            fatalError("unexpected hookConfig")
        }

        hook?.runIfAbnormal(command: cmd, parsed: parsed, at: tmp)

        if let hook {
            if expectAbnormal {
                #expect(hook.runs == 1)
                if row.hookConfig == "succeeds" {
                    let recorded = try String(contentsOf: marker, encoding: .utf8)
                    #expect(!recorded.isEmpty)
                    #expect(hook.warnings.isEmpty)
                } else {
                    #expect(hook.warnings.count == 1)
                    #expect(hook.warnings[0].contains("after_abnormal_exit hook failed"))
                }
            } else {
                #expect(hook.runs == 0)
                #expect(hook.warnings.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: marker.path))
            }
        }
    }
}

@Test func projectConfigParsesAndValidatesAfterAbnormalExit() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v070-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let toml = tmp.appendingPathComponent("tmt.toml")
    try """
    kill_grace = 5
    after_abnormal_exit = "python3 scripts/reap.py"
    """.write(to: toml, atomically: true, encoding: .utf8)
    let cfg = try ProjectConfig.load(from: toml)
    #expect(cfg.killGrace == 5)
    #expect(cfg.afterAbnormalExit == "python3 scripts/reap.py")

    let bad = tmp.appendingPathComponent("bad.json")
    try "{\"after_abnormal_exit\": \"echo hi\\u0007\"}".write(to: bad, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) {
        _ = try ProjectConfig.load(from: bad)
    }
}

@Test func baselineFailureThrowsStructuredReportAndCLIWritesJSON() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v070-basefail-\(UUID().uuidString)", isDirectory: true)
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
    public func isPositive(_ x: Int) -> Bool {
        return x > 0
    }
    """.write(to: tmp.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    try """
    import Testing
    @testable import Demo
    @Test func failingBaseline() {
        #expect(isPositive(5) == false)
    }
    """.write(to: tmp.appendingPathComponent("Tests/DemoTests/DemoTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swift = "/usr/bin/swift"
    #else
    let swift = "swift"
    #endif
    let config = Configuration(project: tmp, swift: swift)
    do {
        _ = try Campaign.run(config)
        Issue.record("Expected TMTError with baseline report")
    } catch let failure as TMTError {
        let report = try #require(failure.report)
        #expect(report.evaluation == "baseline-failed")
        #expect(report.exitCode == 1)
        #expect(report.stats.baselineFailure != nil)
        #expect(report.stats.killGraceExited == 0)
        #expect(report.stats.killGraceEscalations == 0)
        let data = try Reporting.report(report, as: .json)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["evaluation"] as? String == "baseline-failed")
        let statsObj = try #require(obj["stats"] as? [String: Any])
        #expect(statsObj["baselineFailure"] as? String != nil)
    }
}

@Test func sharedControlAndReachabilityMismatchProduceActionableWarnings() throws {
    let failedRun = TestResult(
        state: .failed,
        inventory: ["swift-testing:Suite.testA()", "swift-testing:Suite.testB()"],
        failedTests: ["swift-testing:Suite.testB()"],
        detail: "Assertion failed"
    )
    let failedMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: failedRun,
        expectedInventory: ["swift-testing:Suite.testA()", "swift-testing:Suite.testB()"],
        writeError: false
    )
    #expect(failedMsg.contains("failed tests: swift-testing:Suite.testB()"))

    let mismatchRun = TestResult(
        state: .passed,
        inventory: ["swift-testing:Suite.testA()", "swift-testing:Suite.testExtra()"],
        failedTests: [],
        detail: ""
    )
    let mismatchMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: mismatchRun,
        expectedInventory: ["swift-testing:Suite.testA()", "swift-testing:Suite.testMissing()"],
        writeError: false
    )
    #expect(mismatchMsg.contains("missing: swift-testing:Suite.testMissing()"))
    #expect(mismatchMsg.contains("extra: swift-testing:Suite.testExtra()"))

    let writeErrMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: failedRun,
        expectedInventory: [],
        writeError: true
    )
    #expect(writeErrMsg.contains("trace write error"))

    // End-to-end check: test fails only when instrumented trace env is active -> shared control fails -> warning recorded & source fallback succeeds
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v070-ctrl-\(UUID().uuidString)", isDirectory: true)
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

    try """
    import Foundation
    import Testing
    @testable import Demo
    @Test func failsOnlyUnderTrace() {
        #expect(ProcessInfo.processInfo.environment["TMT_SWIFT_RUN_TRACE"] == nil)
        #expect(check(10) == true)
        #expect(check(9) == false)
    }
    """.write(to: tmp.appendingPathComponent("Tests/DemoTests/DemoTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swift = "/usr/bin/swift"
    #else
    let swift = "swift"
    #endif
    let config = Configuration(project: tmp, swift: swift)
    let report = try Campaign.run(config)
    let warnings = report.stats.warnings ?? []
    #expect(warnings.contains { $0.contains("Shared control run") && $0.contains("failsOnlyUnderTrace") })
    #expect(report.stats.sourceRoutes?["shared-control-mismatch"] ?? 0 > 0)
}

@Test func scannerTreatsStructuredLoggerMetadataKeysAsMessageStrings() throws {
    let source = """
    func handle(_ err: Error, host: String, logger: Logger, appLogger: AppLogger) {
        logger.error("coordinator exited", metadata: ["error": "\\(err)", "phase": "shutdown"])
        appLogger.info("connected", metadata: ["host": "production"])
        logger[metadataKey: "request_id"] = "abc"
        let nonLogDict = ["error": "value"]
        _ = nonLogDict
        process(metadata: ["not_log_key": "x"])
    }
    """
    let all = try Scanner.scan(file: "Log.swift", source: source, full: true, excludeMessageStrings: false)
    let filtered = try Scanner.scan(file: "Log.swift", source: source, full: true, excludeMessageStrings: true)

    let allStrings = all.filter { $0.rule == "string-empty" }
    let filteredStrings = filtered.filter { $0.rule == "string-empty" }
    let remainingBefores = Set(filteredStrings.map(\.before))

    // Messages and structured logger metadata keys should be excluded
    #expect(allStrings.contains { $0.before == "\"error\"" })
    #expect(!remainingBefores.contains("\"coordinator exited\""))
    #expect(!remainingBefores.contains("\"phase\""))
    #expect(!remainingBefores.contains("\"host\""))
    #expect(!remainingBefores.contains("\"request_id\""))

    // Metadata values and non-logger dictionary keys must NOT be excluded
    #expect(remainingBefores.contains("\"shutdown\""))
    #expect(remainingBefores.contains("\"production\""))
    #expect(remainingBefores.contains("\"abc\""))
    #expect(remainingBefores.contains("\"value\""))
    #expect(remainingBefores.contains("\"not_log_key\""))
    // The non-logger dictionary's "error" key on line 5 must remain, while logger's "error" key on line 2 was excluded
    #expect(filteredStrings.contains { $0.before == "\"error\"" && $0.line == 5 })
    #expect(!filteredStrings.contains { $0.before == "\"error\"" && $0.line == 2 })
}

@Test func baselineFailedReportsAreRejectedByReplayAndRenderedInAllFormats() throws {
    var stats = RunStats()
    stats.baselineFailure = "Baseline tests failed: <boom> & exit=1"
    let failedReport = Report(findings: [], stats: stats, elapsedSeconds: 1.2, evaluation: "baseline-failed")

    let jsonData = try Reporting.report(failedReport, as: .json)
    let jsonlData = try Reporting.report(failedReport, as: .jsonl)
    #expect(throws: TMTError.self) {
        _ = try Reporting.replayCandidates(jsonData)
    }
    #expect(throws: TMTError.self) {
        _ = try Reporting.replayCandidates(jsonlData)
    }

    // Complete 0-candidate report must still be accepted by replayCandidates
    let emptyComplete = Report(findings: [], stats: RunStats(), elapsedSeconds: 0.1)
    #expect(try Reporting.replayCandidates(Reporting.report(emptyComplete, as: .json)).isEmpty)
    #expect(try Reporting.replayCandidates(Reporting.report(emptyComplete, as: .jsonl)).isEmpty)

    let md = String(decoding: try Reporting.report(failedReport, as: .markdown), as: UTF8.self)
    #expect(md.contains("`baseline-failed`"))
    #expect(md.contains("## Baseline Failed"))
    #expect(md.contains("&lt;boom&gt;"))
    #expect(!md.contains("No unsuppressed test gaps"))

    let html = String(decoding: try Reporting.report(failedReport, as: .html), as: UTF8.self)
    #expect(html.contains("baseline-failed"))
    #expect(html.contains("Baseline failed:"))
    #expect(html.contains("&lt;boom&gt; &amp; exit=1"))

    let sarifData = try Reporting.report(failedReport, as: .sarif)
    let sarifObj = try #require(try JSONSerialization.jsonObject(with: sarifData) as? [String: Any])
    let runs = try #require(sarifObj["runs"] as? [[String: Any]])
    let invocations = try #require(runs[0]["invocations"] as? [[String: Any]])
    #expect(invocations[0]["executionSuccessful"] as? Bool == false)
    let notifications = try #require(invocations[0]["toolExecutionNotifications"] as? [[String: Any]])
    let msg = try #require((notifications[0]["message"] as? [String: Any])?["text"] as? String)
    #expect(msg.contains("Baseline failed:"))
}

@Test func baselineBuildSpawnErrorWrapsStructuredBaselineFailureReport() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v070-spawn-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo")])
    """.write(to: tmp.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try """
    public func f(_ x: Int) -> Bool { return x > 0 }
    """.write(to: tmp.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    // Fake swift that succeeds for `swift package dump-package` during discovery, then fails with exec/spawn error on build
    let fakeSwift = tmp.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "package" ]; then
        echo '{"targets":[{"name":"Demo","path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}'
        exit 0
    fi
    exit 1
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    let config = Configuration(project: tmp, swift: fakeSwift.path)
    do {
        _ = try Campaign.run(config)
        Issue.record("Expected baseline failure TMTError")
    } catch let error as TMTError {
        let report = try #require(error.report)
        #expect(report.evaluation == "baseline-failed")
        #expect(report.exitCode == 1)
    }
}
