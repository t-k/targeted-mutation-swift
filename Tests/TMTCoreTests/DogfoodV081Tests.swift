import Dispatch
import Foundation
import Testing
@testable import TMTCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@Test func interruptionExitCodeAndSignalNameReflectSignal() {
    #expect(Interruptions.exitCode(forSignal: 0) == 130)
    #expect(Interruptions.signalName(forSignal: 0) == nil)
    #expect(Interruptions.exitCode(forSignal: SIGINT) == 130)
    #expect(Interruptions.signalName(forSignal: SIGINT) == "SIGINT")
    #expect(Interruptions.exitCode(forSignal: SIGTERM) == 143)
    #expect(Interruptions.signalName(forSignal: SIGTERM) == "SIGTERM")
    #expect(Interruptions.exitCode(forSignal: SIGHUP) == 128 + SIGHUP)
    #expect(Interruptions.signalName(forSignal: SIGHUP) == "signal \(SIGHUP)")
}

private func locateCLIBinary() -> URL? {
    let fm = FileManager.default
    let testExec = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).standardizedFileURL
    let testBinDir = testExec.deletingLastPathComponent()
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var candidates: [URL] = [
        testBinDir.appendingPathComponent("targeted-mutation-swift"),
        testBinDir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("targeted-mutation-swift"),
        packageRoot.appendingPathComponent(".build/out/Products/Debug/targeted-mutation-swift"),
        packageRoot.appendingPathComponent(".build/debug/targeted-mutation-swift")
    ]
    // Deduplicate while preserving priority (current test build directory first)
    var seen: Set<String> = []
    candidates = candidates.filter { seen.insert($0.standardizedFileURL.path).inserted }
    return candidates.first { fm.isExecutableFile(atPath: $0.path) }
}

private func waitForFile(_ url: URL, timeoutSeconds: Double = 10.0) -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
    while ContinuousClock.now < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return FileManager.default.fileExists(atPath: url.path)
}

private final class UncheckedProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

private func waitForProcessExit(_ proc: Process, timeoutSeconds: Double = 10.0) -> Bool {
    let done = DispatchSemaphore(value: 0)
    let box = UncheckedProcessBox(proc)
    DispatchQueue.global(qos: .userInitiated).async {
        box.process.waitUntilExit()
        done.signal()
    }
    return done.wait(timeout: .now() + timeoutSeconds) == .success
}

@Test func cliSigtermDuringSharedReplayFlushesPartialJSONAndCleansUp() throws {
    guard let cliBinary = locateCLIBinary() else {
        Issue.record("CLI binary not found; run swift build first")
        return
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v081-sigterm-shared-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    let isolatedTmp = root.appendingPathComponent("tmp", isDirectory: true)
    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: isolatedTmp, withIntermediateDirectories: true)
    try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [.target(name: "Demo")]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func check(_ x: Int) -> Bool {
        return x >= 10
    }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let trial2Started = stateDir.appendingPathComponent("trial2-started")
    let counterFile = stateDir.appendingPathComponent("counter")
    let checkpointURL = root.appendingPathComponent("checkpoint.jsonl")

    let driver = root.appendingPathComponent("fake-swift.sh")
    let script = """
    #!/bin/sh
    set -eu
    case "$1" in
      package)
        printf '%s\\n' '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}'
        ;;
      build)
        exit 0
        ;;
      test)
        if [ -n "${TMT_SWIFT_RUN_TRACE:-}" ] && [ -n "${TMT_SWIFT_RUN_SITE:-}" ] && [ -n "${TMT_SWIFT_RUN_VARIANT:-}" ]; then
          # Replay trial
          count=0
          if [ -f "\(counterFile.path)" ]; then count=$(cat "\(counterFile.path)"); fi
          count=$((count + 1))
          printf '%s' "$count" > "\(counterFile.path)"
          : > "${TMT_SWIFT_RUN_TRACE}/r-${TMT_SWIFT_RUN_SITE}"
          : > "${TMT_SWIFT_RUN_TRACE}/a-${TMT_SWIFT_RUN_VARIANT}"
          if [ "$count" -eq 1 ]; then
            printf '%s\\n' "Test Case '-[DemoTests testCheck]' failed (0.001 seconds)." \\
              "Test Suite 'All tests' failed at 2026-11-30." "Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds"
            exit 1
          else
            : > "\(trial2Started.path)"
            sleep 30
            exit 0
          fi
        elif [ -n "${TMT_SWIFT_RUN_TRACE:-}" ]; then
          # Shared control run: emit pass
          printf '%s\\n' "Test Case '-[DemoTests testCheck]' passed (0.001 seconds)." \\
            "Test Suite 'All tests' passed at 2026-11-30." "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds"
          exit 0
        else
          # Ordinary baseline
          printf '%s\\n' "Test Case '-[DemoTests testCheck]' passed (0.001 seconds)." \\
            "Test Suite 'All tests' passed at 2026-11-30." "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds"
          exit 0
        fi
        ;;
    esac
    """
    try script.write(to: driver, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)

    let proc = Process()
    proc.executableURL = cliBinary
    proc.arguments = [
        "analyze", project.path,
        "--no-config",
        "--swift", driver.path,
        "--format", "json",
        "--progress",
        "--checkpoint", checkpointURL.path
    ]
    var env = ProcessInfo.processInfo.environment
    env["TMPDIR"] = isolatedTmp.path
    proc.environment = env

    let stdoutFile = root.appendingPathComponent("stdout.json")
    let stderrFile = root.appendingPathComponent("stderr.log")
    _ = fm.createFile(atPath: stdoutFile.path, contents: nil)
    _ = fm.createFile(atPath: stderrFile.path, contents: nil)
    let stdoutHandle = try FileHandle(forWritingTo: stdoutFile)
    let stderrHandle = try FileHandle(forWritingTo: stderrFile)
    defer {
        try? stdoutHandle.close()
        try? stderrHandle.close()
    }
    proc.standardOutput = stdoutHandle
    proc.standardError = stderrHandle
    try proc.run()
    defer {
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            _ = waitForProcessExit(proc, timeoutSeconds: 5)
        }
    }

    guard waitForFile(trial2Started, timeoutSeconds: 10) else {
        Issue.record("Timed out waiting for second shared replay trial to start")
        return
    }
    kill(proc.processIdentifier, SIGTERM)
    guard waitForProcessExit(proc, timeoutSeconds: 10) else {
        Issue.record("CLI did not exit within 10s after SIGTERM")
        return
    }

    let stdoutData = try Data(contentsOf: stdoutFile)
    let stderrText = try String(contentsOf: stderrFile, encoding: .utf8)

    #expect(proc.terminationReason == .exit)
    #expect(proc.terminationStatus == 143, "Expected exit 143 on SIGTERM, got \(proc.terminationStatus); stderr: \(stderrText)")
    #expect(!stdoutData.isEmpty, "Expected non-empty JSON report on stdout after SIGTERM; stderr: \(stderrText)")

    let report = try JSONDecoder().decode(Report.self, from: stdoutData)
    #expect(report.schema == 1)
    #expect(report.evaluation == "incomplete")
    #expect(report.stats.interrupted == true)
    #expect((report.stats.unevaluated ?? 0) > 0)
    #expect(report.findings.contains(where: { $0.status == .killed }))
    #expect(report.findings.contains(where: { $0.status == .error && $0.evidence == "interrupted" }))
    #expect(stderrText.contains("Received SIGTERM"))

    let checkpointText = try String(contentsOf: checkpointURL, encoding: .utf8)
    let checkpointLines = checkpointText.split(whereSeparator: \.isNewline)
    #expect(checkpointLines.count >= 2, "Expected header + at least 1 completed finding in checkpoint before SIGTERM")

    let leftovers = (try? fm.contentsOfDirectory(atPath: isolatedTmp.path))?.filter { $0.hasPrefix("tmt-swift-") } ?? []
    #expect(leftovers.isEmpty, "Temporary workspace directories leaked after SIGTERM: \(leftovers)")
}

@Test func cliSigtermDuringSourceOnlyFlushesPartialJSON() throws {
    guard let cliBinary = locateCLIBinary() else {
        Issue.record("CLI binary not found; run swift build first")
        return
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v081-sigterm-source-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    let isolatedTmp = root.appendingPathComponent("tmp", isDirectory: true)
    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: isolatedTmp, withIntermediateDirectories: true)
    try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [.target(name: "Demo")]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func check(_ x: Int) -> Bool {
        return x >= 10
    }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let trial2Started = stateDir.appendingPathComponent("trial2-started")
    let counterFile = stateDir.appendingPathComponent("counter")
    let jsonOutURL = root.appendingPathComponent("out.json")

    let driver = root.appendingPathComponent("fake-swift.sh")
    let script = """
    #!/bin/sh
    set -eu
    case "$1" in
      package)
        printf '%s\\n' '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}'
        ;;
      build)
        exit 0
        ;;
      test)
        count=0
        if [ -f "\(counterFile.path)" ]; then count=$(cat "\(counterFile.path)"); fi
        count=$((count + 1))
        printf '%s' "$count" > "\(counterFile.path)"
        if [ "$count" -eq 1 ]; then
          # Ordinary baseline
          printf '%s\\n' "Test Case '-[DemoTests testCheck]' passed (0.001 seconds)." \\
            "Test Suite 'All tests' passed at 2026-11-30." "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds"
          exit 0
        elif [ "$count" -eq 2 ]; then
          # First source mutant -> killed
          printf '%s\\n' "Test Case '-[DemoTests testCheck]' failed (0.001 seconds)." \\
            "Test Suite 'All tests' failed at 2026-11-30." "Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds"
          exit 1
        else
          # Second source mutant -> wait for SIGTERM
          : > "\(trial2Started.path)"
          sleep 30
          exit 0
        fi
        ;;
    esac
    """
    try script.write(to: driver, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)

    let proc = Process()
    proc.executableURL = cliBinary
    proc.arguments = [
        "analyze", project.path,
        "--no-config",
        "--source-only",
        "--jobs", "1",
        "--swift", driver.path,
        "--json-out", jsonOutURL.path
    ]
    var env = ProcessInfo.processInfo.environment
    env["TMPDIR"] = isolatedTmp.path
    proc.environment = env

    let stdoutFile = root.appendingPathComponent("stdout.log")
    let stderrFile = root.appendingPathComponent("stderr.log")
    _ = fm.createFile(atPath: stdoutFile.path, contents: nil)
    _ = fm.createFile(atPath: stderrFile.path, contents: nil)
    let stdoutHandle = try FileHandle(forWritingTo: stdoutFile)
    let stderrHandle = try FileHandle(forWritingTo: stderrFile)
    defer {
        try? stdoutHandle.close()
        try? stderrHandle.close()
    }
    proc.standardOutput = stdoutHandle
    proc.standardError = stderrHandle
    try proc.run()
    defer {
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            _ = waitForProcessExit(proc, timeoutSeconds: 5)
        }
    }

    guard waitForFile(trial2Started, timeoutSeconds: 10) else {
        Issue.record("Timed out waiting for second source-only trial to start")
        return
    }
    kill(proc.processIdentifier, SIGTERM)
    guard waitForProcessExit(proc, timeoutSeconds: 10) else {
        Issue.record("CLI did not exit within 10s after SIGTERM")
        return
    }

    let stderrText = try String(contentsOf: stderrFile, encoding: .utf8)
    #expect(proc.terminationReason == .exit)
    #expect(proc.terminationStatus == 143, "Expected exit 143 on SIGTERM, got \(proc.terminationStatus); stderr: \(stderrText)")
    #expect(fm.fileExists(atPath: jsonOutURL.path), "Expected --json-out file to exist after SIGTERM")

    let jsonData = try Data(contentsOf: jsonOutURL)
    #expect(!jsonData.isEmpty, "Expected non-empty --json-out file after SIGTERM")
    let report = try JSONDecoder().decode(Report.self, from: jsonData)
    #expect(report.stats.interrupted == true)
    #expect(report.findings.contains(where: { $0.status == .killed }))
    #expect(report.findings.contains(where: { $0.status == .error && $0.evidence == "interrupted" }))

    let leftovers = (try? fm.contentsOfDirectory(atPath: isolatedTmp.path))?.filter { $0.hasPrefix("tmt-swift-") } ?? []
    #expect(leftovers.isEmpty, "Temporary workspace directories leaked after SIGTERM: \(leftovers)")
}

@Test func checkpointRecordsOwnerAndAliasesIncrementallyBeforeCampaignCompletes() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v081-ckpt-alias-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [.target(name: "Demo")]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    // `return true` produces two candidates with identical ReplayEdit (boolean-literal + return-value),
    // plus `x >= 10` produces another independent candidate evaluated second.
    try """
    public func first() -> Bool { return true }
    public func second(_ x: Int) -> Bool { return x >= 10 }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let checkpointURL = root.appendingPathComponent("checkpoint.jsonl")
    let snapshotLineCountFile = stateDir.appendingPathComponent("snapshot-lines")
    let counterFile = stateDir.appendingPathComponent("counter")

    // On the 3rd test invocation (2nd source mutant, after the first owner + its alias have completed),
    // snapshot how many lines are already written to the checkpoint file before finishing.
    let driver = root.appendingPathComponent("fake-swift.sh")
    let script = """
    #!/bin/sh
    set -eu
    case "$1" in
      package)
        printf '%s\\n' '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}'
        ;;
      build)
        exit 0
        ;;
      test)
        count=0
        if [ -f "\(counterFile.path)" ]; then count=$(cat "\(counterFile.path)"); fi
        count=$((count + 1))
        printf '%s' "$count" > "\(counterFile.path)"
        if [ "$count" -eq 3 ]; then
          wc -l < "\(checkpointURL.path)" | tr -d ' ' > "\(snapshotLineCountFile.path)"
        fi
        if [ "$count" -eq 1 ]; then
          printf '%s\\n' "Test Case '-[DemoTests testAll]' passed (0.001 seconds)." \\
            "Test Suite 'All tests' passed at 2026-11-30." "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds"
          exit 0
        else
          printf '%s\\n' "Test Case '-[DemoTests testAll]' failed (0.001 seconds)." \\
            "Test Suite 'All tests' failed at 2026-11-30." "Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds"
          exit 1
        fi
        ;;
    esac
    """
    try script.write(to: driver, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)

    var config = Configuration(project: project, swift: driver.path)
    config.full = true
    config.sourceOnly = true
    config.jobs = 1
    config.checkpoint = checkpointURL

    let report = try Campaign.run(config)
    #expect(report.stats.reusedEdits == 1)

    // Before the second independent mutant finished, checkpoint must already contain:
    // 1 header line + 1 owner finding + 1 alias finding = 3 lines.
    let midRunLines = try Int(String(contentsOf: snapshotLineCountFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
    #expect(midRunLines == 3, "Expected header + owner + alias (3 lines) already flushed to checkpoint mid-run, got \(String(describing: midRunLines))")

    // Also verify --report-only reads all findings including alias as evaluated (0 unevaluated)
    var reportOnlyConfig = config
    reportOnlyConfig.reportOnly = true
    let reconstructed = try Campaign.run(reportOnlyConfig)
    #expect(reconstructed.stats.unevaluated == nil)
    #expect(reconstructed.findings.filter { $0.reusedFrom != nil }.count == 1)
}

@Test func describeControlMismatchDetectsRunSpecificTestNames() {
    let longPrefix = "swift-testing:PasskeyProtectedRoutesSuite/DELETE/v1/console/passkeys/"
    let baselineUUIDs = [
        "\(longPrefix)6059dae8-1111-4222-8333-444455556666/verifyAuthorizationAndAuditTrail()",
        "\(longPrefix)a1b2c3d4-2222-4333-9444-555566667777/verifyAuthorizationAndAuditTrail()"
    ]
    let instrumentedUUIDs = [
        "\(longPrefix)9999aaaa-bbbb-4ccc-8ddd-eeeeffff0000/verifyAuthorizationAndAuditTrail()",
        "\(longPrefix)12345678-9abc-4def-8012-3456789abcde/verifyAuthorizationAndAuditTrail()"
    ]
    let uuidMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: instrumentedUUIDs, failedTests: [], detail: ""),
        expectedInventory: baselineUUIDs,
        writeError: false
    )
    #expect(uuidMsg.contains("run-specific values"), "Expected run-specific value hint for UUID mismatch: \(uuidMsg)")

    // Long hex token (8+ hex chars)
    let hexMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:session(token: deadbeef1234)"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:session(token: cafebabe5678)"],
        writeError: false
    )
    #expect(hexMsg.contains("run-specific values"), "Expected run-specific value hint for hex mismatch: \(hexMsg)")

    // ISO timestamp
    let tsMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:createdAt(2026-11-30T09:45:13Z)"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:createdAt(2026-11-30T09:45:10Z)"],
        writeError: false
    )
    #expect(tsMsg.contains("run-specific values"), "Expected run-specific value hint for timestamp mismatch: \(tsMsg)")

    // 4+ digit numeric ID
    let numMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:order(id: 987654)"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:order(id: 123456)"],
        writeError: false
    )
    #expect(numMsg.contains("run-specific values"), "Expected run-specific value hint for numeric ID mismatch: \(numMsg)")
}

@Test func describeControlMismatchDoesNotFalsePositiveOnOrdinaryDifferences() {
    // Short digits like test1 vs test2 should NOT trigger run-specific values hint
    let shortDigitMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:test2()"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:test1()"],
        writeError: false
    )
    #expect(!shortDigitMsg.contains("run-specific values"), "Unexpected hint for test1 vs test2: \(shortDigitMsg)")

    // Completely unrelated names
    let unrelatedMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:alpha()", "swift-testing:extra()"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:alpha()", "swift-testing:missing()"],
        writeError: false
    )
    #expect(!unrelatedMsg.contains("run-specific values"), "Unexpected hint for unrelated mismatch: \(unrelatedMsg)")

    // Missing only (no extra)
    let missingOnlyMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:alpha()"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:alpha()", "swift-testing:session(6059dae8-1111-4222-8333-444455556666)"],
        writeError: false
    )
    #expect(!missingOnlyMsg.contains("run-specific values"), "Unexpected hint when extra is empty: \(missingOnlyMsg)")

    // Extra only (no missing)
    let extraOnlyMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:alpha()", "swift-testing:session(6059dae8-1111-4222-8333-444455556666)"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:alpha()"],
        writeError: false
    )
    #expect(!extraOnlyMsg.contains("run-specific values"), "Unexpected hint when missing is empty: \(extraOnlyMsg)")
}

@Test func cliSigtermDuringBaselineTestFlushesPartialJSON() throws {
    guard let cliBinary = locateCLIBinary() else {
        Issue.record("CLI binary not found; run swift build first")
        return
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v081-sigterm-baseline-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    let isolatedTmp = root.appendingPathComponent("tmp", isDirectory: true)
    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: isolatedTmp, withIntermediateDirectories: true)
    try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [.target(name: "Demo")]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func check(_ x: Int) -> Bool { return x >= 10 }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let baselineStarted = stateDir.appendingPathComponent("baseline-started")
    let driver = root.appendingPathComponent("fake-swift.sh")
    let script = """
    #!/bin/sh
    set -eu
    case "$1" in
      package)
        printf '%s\\n' '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}'
        ;;
      build)
        exit 0
        ;;
      test)
        : > "\(baselineStarted.path)"
        sleep 30
        exit 0
        ;;
    esac
    """
    try script.write(to: driver, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)

    let proc = Process()
    proc.executableURL = cliBinary
    proc.arguments = [
        "analyze", project.path,
        "--no-config",
        "--swift", driver.path,
        "--format", "json"
    ]
    var env = ProcessInfo.processInfo.environment
    env["TMPDIR"] = isolatedTmp.path
    proc.environment = env

    let stdoutFile = root.appendingPathComponent("stdout.json")
    let stderrFile = root.appendingPathComponent("stderr.log")
    _ = fm.createFile(atPath: stdoutFile.path, contents: nil)
    _ = fm.createFile(atPath: stderrFile.path, contents: nil)
    let stdoutHandle = try FileHandle(forWritingTo: stdoutFile)
    let stderrHandle = try FileHandle(forWritingTo: stderrFile)
    defer {
        try? stdoutHandle.close()
        try? stderrHandle.close()
    }
    proc.standardOutput = stdoutHandle
    proc.standardError = stderrHandle
    try proc.run()
    defer {
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            _ = waitForProcessExit(proc, timeoutSeconds: 5)
        }
    }

    guard waitForFile(baselineStarted, timeoutSeconds: 10) else {
        Issue.record("Timed out waiting for baseline test to start")
        return
    }
    kill(proc.processIdentifier, SIGTERM)
    guard waitForProcessExit(proc, timeoutSeconds: 10) else {
        Issue.record("CLI did not exit within 10s after SIGTERM")
        return
    }

    let stdoutData = try Data(contentsOf: stdoutFile)
    let stderrText = try String(contentsOf: stderrFile, encoding: .utf8)
    #expect(proc.terminationReason == .exit)
    #expect(proc.terminationStatus == 143, "Expected exit 143 on SIGTERM during baseline, got \(proc.terminationStatus); stderr: \(stderrText)")
    #expect(!stdoutData.isEmpty, "Expected non-empty partial JSON on stdout after SIGTERM during baseline; stderr: \(stderrText)")

    let report = try JSONDecoder().decode(Report.self, from: stdoutData)
    #expect(report.stats.interrupted == true)
    #expect(report.evaluation == "incomplete")
    #expect(!report.findings.isEmpty)
    #expect(report.findings.allSatisfy { $0.status == .error && $0.evidence == "interrupted" })
    let leftovers = (try? fm.contentsOfDirectory(atPath: isolatedTmp.path))?.filter { $0.hasPrefix("tmt-swift-") } ?? []
    #expect(leftovers.isEmpty, "Temporary workspace directories leaked after baseline SIGTERM: \(leftovers)")
}

@Test func auditModeRecordsAliasOnlyAfterReconciliation() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v081-audit-alias-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [.target(name: "Demo")]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    // 1. Shared-eligible comparison (`x >= 10`) where shared replay fails (killed) while source replay passes ->
    //    audit-disagreement (incomplete) must NOT be written to checkpoint.
    try """
    public func check(_ x: Int) -> Bool { return x >= 10 }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let auditCheckpoint = root.appendingPathComponent("audit-disagreement.jsonl")
    let driver = root.appendingPathComponent("fake-swift.sh")
    let script = """
    #!/bin/sh
    set -eu
    case "$1" in
      package)
        printf '%s\\n' '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}'
        ;;
      build)
        exit 0
        ;;
      test)
        if [ -n "${TMT_SWIFT_RUN_TRACE:-}" ] && [ -n "${TMT_SWIFT_RUN_SITE:-}" ] && [ -n "${TMT_SWIFT_RUN_VARIANT:-}" ]; then
          : > "${TMT_SWIFT_RUN_TRACE}/r-${TMT_SWIFT_RUN_SITE}"
          : > "${TMT_SWIFT_RUN_TRACE}/a-${TMT_SWIFT_RUN_VARIANT}"
          printf '%s\\n' "Test Case '-[DemoTests testFirst]' failed (0.001 seconds)." \\
            "Test Suite 'All tests' failed at 2026-11-30." "Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds"
          exit 1
        elif grep -q "public func first() -> Bool { return false }" Sources/Demo/Demo.swift 2>/dev/null; then
          printf '%s\\n' "Test Case '-[DemoTests testFirst]' failed (0.001 seconds)." \\
            "Test Suite 'All tests' failed at 2026-11-30." "Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds"
          exit 1
        else
          printf '%s\\n' "Test Case '-[DemoTests testFirst]' passed (0.001 seconds)." \\
            "Test Suite 'All tests' passed at 2026-11-30." "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds"
          exit 0
        fi
        ;;
    esac
    """
    try script.write(to: driver, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)

    var auditConfig = Configuration(project: project, swift: driver.path)
    auditConfig.audit = true
    auditConfig.jobs = 1
    auditConfig.checkpoint = auditCheckpoint

    let auditReport = try Campaign.run(auditConfig)
    #expect(auditReport.stats.mutationReplays > 0, "Expected shared replay to run before source audit")
    #expect(auditReport.findings.allSatisfy { $0.status == .auditDisagreement }, "Expected all findings to be audit-disagreement")
    let auditLines = try String(contentsOf: auditCheckpoint, encoding: .utf8).split(whereSeparator: \.isNewline)
    #expect(auditLines.count == 1, "Audit-disagreement (incomplete) findings must not be written to checkpoint")

    // 2. Identical-edit alias (`return true`) under --audit writes both owner and alias to checkpoint once resolved.
    try """
    public func first() -> Bool { return true }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)
    let aliasCheckpoint = root.appendingPathComponent("audit-alias.jsonl")
    var aliasConfig = Configuration(project: project, swift: driver.path)
    aliasConfig.full = true
    aliasConfig.audit = true
    aliasConfig.jobs = 1
    aliasConfig.checkpoint = aliasCheckpoint

    let aliasReport = try Campaign.run(aliasConfig)
    #expect(aliasReport.stats.reusedEdits == 1)
    #expect(aliasReport.findings.count == 2)
    #expect(aliasReport.findings.filter { $0.reusedFrom != nil }.count == 1)
    let aliasLines = try String(contentsOf: aliasCheckpoint, encoding: .utf8).split(whereSeparator: \.isNewline)
    #expect(aliasLines.count == 3, "Expected header + owner + alias (3 lines) in checkpoint")
}
