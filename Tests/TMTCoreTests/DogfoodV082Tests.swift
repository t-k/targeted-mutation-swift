import Foundation
import Testing
@testable import TMTCore

@Test func timeoutDetailFormatsAllPICTCombinations() {
    // Covers all 9 rows of docs.local/coverage-ledger/dogfood-v082-diagnostics.tsv
    // Row 1: test, explicit, present, nonempty, finding
    let row1 = Campaign.formatTimeoutDetail(
        kind: .test,
        elapsed: 15.2,
        limit: 15,
        isAdaptive: false,
        detail: "process timedOut=true signal=9 (SIGKILL)"
    )
    #expect(row1.hasPrefix("Test timed out after 15.2s (timeout limit: 15s; pass --timeout <SECONDS> to increase)\n"))
    #expect(row1.contains("process timedOut=true signal=9 (SIGKILL)"))

    // Row 2: test, adaptive, present, nonempty, finding
    let row2 = Campaign.formatTimeoutDetail(
        kind: .test,
        elapsed: 10.3,
        limit: 10,
        isAdaptive: true,
        detail: "process timedOut=true"
    )
    #expect(row2.hasPrefix("Test timed out after 10.3s (adaptive timeout limit: 10s; pass --timeout <SECONDS> to increase)\n"))
    #expect(row2.contains("process timedOut=true"))

    // Row 3: test, adaptive, absent, empty, finding
    let row3 = Campaign.formatTimeoutDetail(
        kind: .test,
        elapsed: nil,
        limit: 12.5,
        isAdaptive: true,
        detail: ""
    )
    #expect(row3 == "Test timed out (adaptive timeout limit: 12.5s; pass --timeout <SECONDS> to increase)")

    // Row 4: build, explicit, present, nonempty, finding
    let row4 = Campaign.formatTimeoutDetail(
        kind: .build,
        elapsed: 600.4,
        limit: 600,
        isAdaptive: false,
        detail: "Compiling Foo.swift"
    )
    #expect(row4.hasPrefix("Build timed out after 600.4s (build timeout limit: 600s; pass --build-timeout <SECONDS> to increase)\n"))
    #expect(row4.contains("Compiling Foo.swift"))

    // Row 8: build, explicit, absent, empty, finding
    let row8 = Campaign.formatTimeoutDetail(
        kind: .build,
        elapsed: nil,
        limit: 300,
        isAdaptive: false,
        detail: ""
    )
    #expect(row8 == "Build timed out (build timeout limit: 300s; pass --build-timeout <SECONDS> to increase)")
}

@Test func controlMismatchDistinguishesExplicitAndAdaptiveTimeout() {
    // Row 5: test, explicit, present, nonempty, control_mismatch
    let explicitMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "process timedOut=true"),
        expectedInventory: ["swift-testing:a()"],
        writeError: false,
        elapsedSeconds: 30.2,
        timeoutSeconds: 30,
        isAdaptiveTimeout: false
    )
    #expect(explicitMsg.contains("timed out after 30.2s, limit 30s (pass --timeout <SECONDS> to increase)"))
    #expect(!explicitMsg.contains("adaptive limit"))
    #expect(explicitMsg.contains("process timedOut=true"))

    // Row 6: test, adaptive, present, nonempty, control_mismatch
    let adaptiveMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "process timedOut=true"),
        expectedInventory: ["swift-testing:a()"],
        writeError: false,
        elapsedSeconds: 10.1,
        timeoutSeconds: 10,
        isAdaptiveTimeout: true
    )
    #expect(adaptiveMsg.contains("timed out after 10.1s, adaptive limit 10s (pass --timeout <SECONDS> to increase)"))
    #expect(adaptiveMsg.contains("process timedOut=true"))

    // Row 7: test, explicit, present, empty, control_mismatch
    let emptyDetailMsg = Campaign.describeControlMismatch(
        prefix: "Per-test reachability probe for swift-testing:a()",
        run: TestResult(state: .timedOut, inventory: [], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:a()"],
        writeError: false,
        elapsedSeconds: 20.0,
        timeoutSeconds: 20,
        isAdaptiveTimeout: false
    )
    #expect(emptyDetailMsg == "Per-test reachability probe for swift-testing:a() timed out after 20s, limit 20s (pass --timeout <SECONDS> to increase)")

    // Row 9: test, adaptive, absent, nonempty, control_mismatch
    let absentElapsedMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "process timedOut=true"),
        expectedInventory: ["swift-testing:a()"],
        writeError: false,
        elapsedSeconds: nil,
        timeoutSeconds: 12,
        isAdaptiveTimeout: true
    )
    #expect(absentElapsedMsg.contains("timed out adaptive limit 12s (pass --timeout <SECONDS> to increase)"))
}

@Test func controlMismatchHintIncludesMaskedExampleAndSpecificKinds() {
    let uuidMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(
            state: .passed,
            inventory: ["swift-testing:RouteTests/route/9999aaaa-bbbb-4ccc-8ddd-eeeeffff0000()"],
            failedTests: [],
            detail: ""
        ),
        expectedInventory: ["swift-testing:RouteTests/route/6059dae8-1111-4222-8333-444455556666()"],
        writeError: false
    )
    #expect(uuidMsg.contains("run-specific values (UUID)"))
    #expect(uuidMsg.contains("(e.g. swift-testing:RouteTests/route/<UUID>())"))

    let tsMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(
            state: .passed,
            inventory: ["swift-testing:createdAt(2026-11-30T09:45:13Z)"],
            failedTests: [],
            detail: ""
        ),
        expectedInventory: ["swift-testing:createdAt(2026-11-30T09:45:10Z)"],
        writeError: false
    )
    #expect(tsMsg.contains("run-specific values (timestamp)"))
    #expect(tsMsg.contains("(e.g. swift-testing:createdAt(<TIMESTAMP>))"))

    // Control characters inside test display names must be sanitized in the example.
    let dirtyMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(
            state: .passed,
            inventory: ["swift-testing:bad\u{001B}[31m/9999aaaa-bbbb-4ccc-8ddd-eeeeffff0000"],
            failedTests: [],
            detail: ""
        ),
        expectedInventory: ["swift-testing:bad\u{001B}[31m/6059dae8-1111-4222-8333-444455556666"],
        writeError: false
    )
    #expect(dirtyMsg.contains("(e.g. swift-testing:bad/<UUID>)"))
    #expect(!dirtyMsg.contains("\u{001B}"))
}

@Test func campaignMutantTimeoutIncludesEffectiveLimitInFindingDetail() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v082-timeout-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo")])
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func check(_ x: Int) -> Bool {
        return x >= 10
    }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let fakeSwift = root.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "package" ]; then
      printf '{"targets":[{"name":"Demo","path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}\\n'
      exit 0
    fi
    if [ "$1" = "build" ]; then
      exit 0
    fi
    if [ "$1" = "test" ]; then
      if grep -q "x > 10" Sources/Demo/Demo.swift 2>/dev/null; then
        sleep 5
      fi
      printf "Test Suite 'All tests' started at 2026-11-30 00:00:00.000\\n"
      printf "Test Case '-[DemoTests.CheckTests testBoundary]' started.\\n"
      printf "Test Case '-[DemoTests.CheckTests testBoundary]' passed (0.001 seconds).\\n"
      printf "Test Suite 'All tests' passed at 2026-11-30 00:00:00.001.\\n"
      printf "Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\\n"
      exit 0
    fi
    exit 1
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    var config = Configuration(project: project, swift: fakeSwift.path)
    config.sourceOnly = true
    config.rules = ["comparison-boundary"]
    config.timeout = 0.4
    config.jobs = 1

    let report = try Campaign.run(config)
    #expect(report.findings.count == 1)
    let finding = try #require(report.findings.first)
    #expect(finding.status == .timeout)
    let detail = try #require(finding.detail)
    #expect(detail.hasPrefix("Test timed out after "), "Expected timeout summary prefix in detail: \(detail)")
    #expect(detail.contains("timeout limit: 0.4s; pass --timeout <SECONDS> to increase"), "Expected effective limit in detail: \(detail)")
    #expect(detail.contains("process timedOut=true"), "Expected process diagnostic preserved in detail: \(detail)")
}

@Test func testCreatedFailureArtifactDoesNotLeakToOriginalOrNextRun() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v082-artifact-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo")])
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try "public func f() -> Int { 1 }\n".write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let markerFile = root.appendingPathComponent("leak-detected")
    let fakeSwift = root.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "test" ]; then
      if [ -e "testdata/rapid/TestProperty.fail" ]; then
        echo "LEAKED" > "\(markerFile.path)"
        exit 1
      fi
      mkdir -p testdata/rapid
      printf "repro seed\\n" > testdata/rapid/TestProperty.fail
      printf "Test Suite 'All tests' started at 2026-11-30 00:00:00.000\\n"
      printf "Test Case '-[DemoTests.PropTests testProp]' started.\\n"
      printf "Test Case '-[DemoTests.PropTests testProp]' passed (0.001 seconds).\\n"
      printf "Test Suite 'All tests' passed at 2026-11-30 00:00:00.001.\\n"
      printf "Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\\n"
      exit 0
    fi
    exit 0
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    let workspace = try Workspace(project: project, workspace: project)
    defer { try? workspace.cleanup() }
    let lane = try workspace.makeLane("worker")
    let backend = Backend(swift: fakeSwift.path, xcode: nil, filter: nil, buildTimeout: 30, testTimeout: 10, buildJobs: 1, swiftBuildSystem: nil)

    let first = try backend.test(lane)
    let second = try backend.test(lane)

    #expect(first.state == .passed)
    #expect(second.state == .passed)
    #expect(!fm.fileExists(atPath: markerFile.path), "Artifact from first test run leaked into second run")
    #expect(!fm.fileExists(atPath: project.appendingPathComponent("testdata").path), "Artifact leaked into original project working tree")
    #expect(!fm.fileExists(atPath: lane.project.appendingPathComponent("testdata").path), "Artifact remained in lane checkout after restore")
}

@Test func formatLimitAndElapsedSecondsPreservePrecision() {
    #expect(Campaign.formatLimitSeconds(0.001) == "0.001s")
    #expect(Campaign.formatLimitSeconds(0.0011) == "0.002s")
    #expect(Campaign.formatLimitSeconds(0.004) == "0.004s")
    #expect(Campaign.formatLimitSeconds(0.099) == "0.099s")
    #expect(Campaign.formatLimitSeconds(0.101) == "0.101s")
    #expect(Campaign.formatLimitSeconds(0.95) == "0.95s")
    #expect(Campaign.formatLimitSeconds(1.04) == "1.04s")
    #expect(Campaign.formatLimitSeconds(10.04) == "10.04s")
    #expect(Campaign.formatLimitSeconds(12.5) == "12.5s")
    #expect(Campaign.formatLimitSeconds(15.0) == "15s")
    #expect(Campaign.formatLimitSeconds(600.0) == "600s")

    #expect(Campaign.formatElapsedSeconds(0.004) == "0.004s")
    #expect(Campaign.formatElapsedSeconds(0.05) == "0.05s")
    #expect(Campaign.formatElapsedSeconds(0.0995) == "0.1s")
    #expect(Campaign.formatElapsedSeconds(15.2) == "15.2s")
    #expect(Campaign.formatElapsedSeconds(20.0) == "20s")
    #expect(Campaign.formatElapsedSeconds(600.4) == "600.4s")
}

@Test func controlMismatchSanitizesAnsiBeforeTruncationAndPreservesLongPlaceholder() {
    let longPrefix = String(repeating: "z", count: 158)
    let ansiAtBoundary = "swift-testing:\(longPrefix)\u{001B}[31m/route/"
    let msg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(
            state: .passed,
            inventory: ["\(ansiAtBoundary)9999aaaa-bbbb-4ccc-8ddd-eeeeffff0000/order/987654"],
            failedTests: [],
            detail: ""
        ),
        expectedInventory: ["\(ansiAtBoundary)6059dae8-1111-4222-8333-444455556666/order/123456"],
        writeError: false
    )
    #expect(!msg.contains("\u{001B}"), "ANSI escape leaked: \(msg)")
    #expect(!msg.contains("[31m"), "Truncated ANSI fragment leaked: \(msg)")
    #expect(msg.contains("run-specific values (UUID/numeric ID)"), "Expected combined token kinds: \(msg)")
    #expect(msg.contains("<UUID>"), "Expected <UUID> placeholder preserved past 160 chars: \(msg)")
    #expect(msg.contains("<NUM>"), "Expected <NUM> placeholder preserved past 160 chars: \(msg)")

    // Numeric ANSI CSI sequences must be stripped before token detection so they never trigger numeric ID hints.
    let ansiOnlyMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:\u{001B}[5678mplain()"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:\u{001B}[1234mplain()"],
        writeError: false
    )
    #expect(!ansiOnlyMsg.contains("run-specific values"), "Numeric ANSI sequence should not trigger run-specific values hint: \(ansiOnlyMsg)")

    let ansiWithUuidMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(state: .passed, inventory: ["swift-testing:\u{001B}[5678mroute/9999aaaa-bbbb-4ccc-8ddd-eeeeffff0000"], failedTests: [], detail: ""),
        expectedInventory: ["swift-testing:\u{001B}[1234mroute/6059dae8-1111-4222-8333-444455556666"],
        writeError: false
    )
    #expect(ansiWithUuidMsg.contains("run-specific values (UUID)"), "Only UUID should be detected after stripping numeric ANSI CSI: \(ansiWithUuidMsg)")
    #expect(!ansiWithUuidMsg.contains("<NUM>"), "Stripped ANSI digits must not appear as <NUM>: \(ansiWithUuidMsg)")

    // When a leading <UUID> fits in 160 chars and a trailing <TIMESTAMP> straddles the 160-char boundary,
    // truncation must stop before the straddling placeholder and stay within 160 characters.
    let pad = String(repeating: "x", count: 130)
    let straddleMsg = Campaign.describeControlMismatch(
        prefix: "Shared control run",
        run: TestResult(
            state: .passed,
            inventory: ["swift-testing:9999aaaa-bbbb-4ccc-8ddd-eeeeffff0000/\(pad)/2026-11-30T09:45:13Z"],
            failedTests: [],
            detail: ""
        ),
        expectedInventory: ["swift-testing:6059dae8-1111-4222-8333-444455556666/\(pad)/2026-11-30T09:45:10Z"],
        writeError: false
    )
    if let range = straddleMsg.range(of: "(e.g. "), let end = straddleMsg[range.upperBound...].firstIndex(of: ")") {
        let example = String(straddleMsg[range.upperBound..<end])
        #expect(example.count <= 160, "Example exceeded 160 chars (\(example.count)): \(example)")
        #expect(example.contains("<UUID>"), "Leading placeholder should be present: \(example)")
        #expect(!example.contains("<TIME"), "Straddling placeholder should not be cut mid-token: \(example)")
    } else {
        Issue.record("Expected (e.g. ...) example in mismatch message: \(straddleMsg)")
    }
}

@Test func campaignSourceBuildTimeoutIncludesBuildLimitInFindingDetail() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v082-build-timeout-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo")])
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func check(_ x: Int) -> Bool {
        return x >= 10
    }
    """.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let fakeSwift = root.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "package" ]; then
      printf '{"targets":[{"name":"Demo","path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}\\n'
      exit 0
    fi
    if [ "$1" = "build" ]; then
      if grep -q "x > 10" Sources/Demo/Demo.swift 2>/dev/null; then
        printf "Compiling Demo.swift\\n"
        sleep 5
      fi
      exit 0
    fi
    if [ "$1" = "test" ]; then
      printf "Test Suite 'All tests' started at 2026-11-30 00:00:00.000\\n"
      printf "Test Case '-[DemoTests.CheckTests testBoundary]' started.\\n"
      printf "Test Case '-[DemoTests.CheckTests testBoundary]' passed (0.001 seconds).\\n"
      printf "Test Suite 'All tests' passed at 2026-11-30 00:00:00.001.\\n"
      printf "Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\\n"
      exit 0
    fi
    exit 1
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    var config = Configuration(project: project, swift: fakeSwift.path)
    config.sourceOnly = true
    config.rules = ["comparison-boundary"]
    config.buildTimeout = 0.3
    config.timeout = 5
    config.jobs = 1

    let report = try Campaign.run(config)
    #expect(report.findings.count == 1)
    let finding = try #require(report.findings.first)
    #expect(finding.status == .timeout)
    #expect(finding.evidence == "source-build")
    let detail = try #require(finding.detail)
    #expect(detail.hasPrefix("Build timed out after "), "Expected build timeout prefix: \(detail)")
    #expect(detail.contains("build timeout limit: 0.3s; pass --build-timeout <SECONDS> to increase"), "Expected build limit: \(detail)")
    #expect(detail.contains("Compiling Demo.swift"), "Expected partial build output preserved: \(detail)")
}

@Test func campaignSharedReplayTimeoutRecordsRouteReasonAndFallsBack() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v082-shared-timeout-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo")])
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    let code = """
    public func check(_ x: Int) -> Bool {
        return x >= 10
    }
    """
    let site = try #require(try Scanner.scan(file: "Demo.swift", source: code, full: false).first?.schema?.start)
    try code.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    let fakeSwift = root.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "package" ]; then
      printf '{"targets":[{"name":"Demo","path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}\\n'
      exit 0
    fi
    if [ "$1" = "build" ]; then
      exit 0
    fi
    if [ "$1" = "test" ]; then
      if [ -n "$TMT_SWIFT_RUN_VARIANT" ]; then
        sleep 5
      elif [ -n "$TMT_SWIFT_RUN_TRACE" ]; then
        touch "$TMT_SWIFT_RUN_TRACE/r-0_\(site)"
      fi
      if [ -z "$TMT_SWIFT_RUN_TRACE" ] && grep -q "x > 10" Sources/Demo/Demo.swift 2>/dev/null; then
        printf "Test Suite 'All tests' started at 2026-11-30 00:00:00.000\\n"
        printf "Test Case '-[DemoTests.CheckTests testBoundary]' started.\\n"
        printf "Test Case '-[DemoTests.CheckTests testBoundary]' failed (0.001 seconds).\\n"
        printf "Test Suite 'All tests' failed at 2026-11-30 00:00:00.001.\\n"
        printf "Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.001) seconds\\n"
        exit 1
      fi
      printf "Test Suite 'All tests' started at 2026-11-30 00:00:00.000\\n"
      printf "Test Case '-[DemoTests.CheckTests testBoundary]' started.\\n"
      printf "Test Case '-[DemoTests.CheckTests testBoundary]' passed (0.001 seconds).\\n"
      printf "Test Suite 'All tests' passed at 2026-11-30 00:00:00.001.\\n"
      printf "Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\\n"
      exit 0
    fi
    exit 1
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    var config = Configuration(project: project, swift: fakeSwift.path)
    config.rules = ["comparison-boundary"]
    config.timeout = 0.4
    config.jobs = 1
    // The control reaches the site, but replay times out before activation.
    config.probePruning = false

    let report = try Campaign.run(config)
    #expect(report.findings.count == 1)
    let finding = try #require(report.findings.first)
    #expect(finding.status == .killed)
    #expect(finding.evidence == "source-replay")
    #expect(finding.routeReason == "shared-replay-timeout")
    #expect(report.stats.sourceRoutes?["shared-replay-timeout"] == 1)
}

